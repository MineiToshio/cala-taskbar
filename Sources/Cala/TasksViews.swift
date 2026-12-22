import SwiftUI
import AppKit

func tasksTrayTitle(_ count: Int) -> String {
    count == 0 ? tx("Tasks", "Tareas")
        : tx("Tasks · \(count) due today or overdue", "Tareas · \(count) para hoy o vencidas")
}

struct TasksTrayGlyph: View {
    let count: Int
    var needsSignIn = false

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: needsSignIn ? "checklist.unchecked" : "checklist").font(.system(size: 14))
            if needsSignIn {
                Text("!").font(.system(size: 9.5, weight: .bold))
            } else if count > 0 {
                Text(count > 99 ? "99+" : String(count))
                    .font(.system(size: 9.5, weight: .medium)).monospacedDigit().lineLimit(1).fixedSize()
            }
        }
        .accessibilityHidden(true)
    }
}

private func tasksOpenSettings() {
    NotificationCenter.default.post(name: .flyoutHide, object: nil)
    SettingsWindowController.shared.show(detail: .tasks)
}

private struct TasksAppIcon: View {
    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(BarTheme.hex(0x1A73E8)))
            .accessibilityHidden(true)
    }
}

// MARK: - Panel

/// The Tasks panel. The header holds the list switcher and a + button; rows show only the title and a
/// due chip. Clicking a task opens it in place for its details, date, subtasks and delete.
struct TasksPane: View {
    let availableHeight: CGFloat
    @ObservedObject private var service = TasksService.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeAccent) private var accent
    @State private var showCompleted = false
    @State private var listContentHeight: CGFloat = 0
    @State private var dragging: String?
    @State private var dropTarget: String?
    /// The one task whose subtasks show, like an accordion. Everything starts folded.
    @State private var expandedID: String?
    @State private var editing: String?
    @State private var newList = ""
    @State private var submittingList = false
    @State private var creatingList = false
    @FocusState private var newListFocused: Bool

    static let newTaskID = "new"
    static func subtaskID(_ parent: String) -> String { "sub:" + parent }

    private var dark: Bool { scheme == .dark }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            switch service.phase {
            case .unavailable:
                message("checklist", tx("Google Tasks isn’t available in this build", "Google Tasks no está disponible en esta compilación"))
            case .disconnected:
                message("checklist", tx("Connect Google Tasks", "Conecta Google Tasks"),
                        tx("Your tasks, synced with your phone, Gmail and Calendar.",
                           "Tus tareas, sincronizadas con tu celular, Gmail y Calendar."))
                Row(icon: "person.crop.circle.badge.plus", title: tx("Connect…", "Conectar…"), action: tasksOpenSettings)
            case .connecting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(tx("Waiting for Google in your browser…", "Esperando a Google en tu navegador…")).font(.system(size: 12))
                }.padding(.vertical, 6)
            case .needsSignIn:
                Row(icon: "exclamationmark.triangle", title: tx("Sign in to Google again", "Vuelve a iniciar sesión en Google"),
                    subtitle: service.connectError ?? tx("Google ended Cala’s access. Your tasks are safe.", "Google cerró el acceso de Cala. Tus tareas están a salvo.")) {
                    service.connect()
                }
            case .connected:
                if service.shownLists.isEmpty { chooseLists } else { tasksBody }
            }
        }
        .onAppear { service.panelOpened() }
        .onChange(of: service.currentListID) { _, _ in showCompleted = false; editing = nil; expandedID = nil }
        .onDisappear { service.panelClosed(); showCompleted = false; editing = nil; expandedID = nil }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { _ in
            NotificationCenter.default.post(name: .flyoutRefit, object: nil)
        }
    }

    private var connectedWithLists: Bool { service.phase == .connected && !service.shownLists.isEmpty }

    private var header: some View {
        HStack(spacing: 8) {
            TasksAppIcon()
            if connectedWithLists, let current = service.currentListID ?? service.shownLists.first?.id {
                listPicker(service.shownLists, current: current)
            } else {
                Text(tx("Tasks", "Tareas")).font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }
            let count = service.attentionCount
            if count > 0 {
                Text(tx("\(count) today", "\(count) hoy"))
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .padding(.horizontal, 7).frame(height: 18)
                    .background(Capsule().fill(accent.opacity(0.16)))
                    .fixedSize()
                    .help(tx("Due today or overdue", "Para hoy o vencidas"))
            }
            Spacer(minLength: 4)
            if service.syncing { ProgressView().controlSize(.mini) }
            if connectedWithLists {
                iconButton("plus", tx("New task (⌘N)", "Nueva tarea (⌘N)")) {
                    editing = editing == Self.newTaskID ? nil : Self.newTaskID
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            if service.phase == .connected {
                iconButton("arrow.clockwise", tx("Refresh", "Actualizar")) { service.refresh(force: true) }
            }
            iconButton("gearshape", tx("Tasks Settings", "Configuración de tareas"), action: tasksOpenSettings)
        }
    }

    /// The list name; its menu switches between the lists turned on, creates one or opens the settings.
    private func listPicker(_ lists: [GTaskList], current: String) -> some View {
        let title = lists.first { $0.id == current }?.title ?? tx("Tasks", "Tareas")
        return Menu {
            ForEach(lists) { list in
                Button {
                    service.selectedListID = list.id
                    showCompleted = false
                    editing = nil
                } label: {
                    if list.id == current { Label(list.title, systemImage: "checkmark") } else { Text(list.title) }
                }
            }
            Divider()
            Button(tx("New List…", "Nueva lista…")) { creatingList = true; newListFocused = true }
            Button(tx("Show or Hide Lists…", "Mostrar u ocultar listas…"), action: tasksOpenSettings)
        } label: {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).opacity(0.6)
            }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .tint(.primary)
        .help(tx("Switch list", "Cambiar de lista"))
        .accessibilityLabel(tx("List: \(title)", "Lista: \(title)"))
    }

    // MARK: First run: which lists

    private var chooseLists: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tx("Choose the lists Cala shows. Your other lists stay in Google Tasks.",
                    "Elige qué listas ve Cala. Tus otras listas se quedan en Google Tasks."))
                .font(.system(size: 12)).flyoutSecondary().fixedSize(horizontal: false, vertical: true)
            if service.lists.isEmpty && service.syncing {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            ForEach(service.lists) { list in
                Row(icon: "list.bullet", title: list.title) { service.setShown(list.id, true) }
            }
            newListField
            problems
        }
    }

    private var newListField: some View {
        HStack(spacing: 6) {
            Image(systemName: "plus").flyoutSecondary().accessibilityHidden(true)
            TextField(tx("New list (e.g. Work)", "Nueva lista (p. ej. Trabajo)"), text: $newList)
                .textFieldStyle(.plain).font(.system(size: 12))
                .focused($newListFocused)
                .onSubmit(createList)
                .onExitCommand { newList = ""; creatingList = false }
        }
        .padding(7).flyoutSection()
    }

    private func createList() {
        guard !submittingList, TasksLogic.cleanTitle(newList) != nil else { return }
        let submitted = newList
        submittingList = true
        Task {
            defer { submittingList = false }
            if await service.createList(submitted), newList == submitted {
                newList = ""
                creatingList = false
            }
        }
    }

    @ViewBuilder private var problems: some View {
        if let notice = service.notice {
            noticeLine(notice) { service.notice = nil }
        } else if let problem = service.syncProblem {
            noticeLine(problem.message, dismiss: nil)
        }
    }

    // MARK: Tasks

    private var tasksBody: some View {
        let lists = service.shownLists
        let listID = service.currentListID ?? lists[0].id
        let rows = TasksLogic.ordered(service.pending[listID] ?? [])
        // Like Mail: the list stops growing at about 8 rows; the rest scrolls.
        let cap = min(max(80, availableHeight - 200), 320)
        let measured = listContentHeight > 0 ? listContentHeight : CGFloat(rows.count) * 34
        return VStack(alignment: .leading, spacing: 8) {
            let incomplete = service.incompletePending.contains(listID)
            if creatingList { newListField }
            problems
            if incomplete { incompleteLine }
            if editing == Self.newTaskID {
                TaskComposer(location: TaskDraftLocation(account: service.email ?? "", listID: listID, itemID: nil), dark: dark) {
                    editing = nil
                }
                .id(listID)
            }
            if rows.isEmpty {
                if service.loadingLists.contains(listID) && service.pending[listID] == nil {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 56)
                } else if editing != Self.newTaskID && !incomplete {
                    emptyState
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 1) {
                            ForEach(listItems(rows), id: \.id) { item in
                                switch item {
                                case .task(let row, let count, let siblings):
                                    taskRow(row, subtasks: count, siblings: siblings, listID: listID).id(item.id)
                                case .composer(let parent):
                                    TaskComposer(location: TaskDraftLocation(account: service.email ?? "", listID: listID, itemID: parent),
                                                 dark: dark) { editing = nil }
                                        .padding(.leading, 26)
                                        .id(item.id)
                                }
                            }
                        }
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { listContentHeight = $0 }
                    }
                    .scrollIndicators(.automatic)
                    .frame(height: min(cap, max(34, measured)))
                    .onChange(of: editing) { _, new in
                        follow(editing: new, listID: listID)
                        // Bring the opened task or the new-subtask field into view once it is laid out.
                        guard let new, new != Self.newTaskID else { return }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(60))
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(new, anchor: nil) }
                        }
                    }
                }
            }
            completedSection(listID: listID)
            Divider()
            Row(icon: "arrow.up.forward.app", title: tx("Open Google Tasks", "Abrir Google Tasks")) {
                NotificationCenter.default.post(name: .flyoutHide, object: nil)
                NSWorkspace.shared.open(URL(string: "https://tasks.google.com/")!)
            }
        }
    }

    // MARK: Collapse, subtask composer place, drag and drop

    /// Opening a task, or adding a subtask to it, unfolds that task and folds the one before.
    private func follow(editing id: String?, listID: String) {
        guard let id else { return }
        if id.hasPrefix("sub:") { expandedID = String(id.dropFirst(4)); return }
        guard id != Self.newTaskID, let task = service.pending[listID]?.first(where: { $0.id == id }) else { return }
        expandedID = task.parent ?? task.id
    }

    private enum ListItem {
        case task(row: (task: GTask, depth: Int), subtasks: Int, siblings: [String])
        case composer(parent: String)
        var id: String {
            switch self {
            case .task(let row, _, _): row.task.id
            case .composer(let parent): TasksPane.subtaskID(parent)
            }
        }
    }

    /// The rows to show: subtasks of folded tasks are left out, and the new-subtask field sits after the
    /// task's last subtask, where the new subtask will land.
    private func listItems(_ rows: [(task: GTask, depth: Int)]) -> [ListItem] {
        let roots = rows.filter { $0.depth == 0 }.map(\.task.id)
        var children: [String: [String]] = [:]
        for row in rows where row.depth == 1 { children[row.task.parent ?? "", default: []].append(row.task.id) }
        var items: [ListItem] = []
        func composerAfter(_ parent: String) {
            if editing == Self.subtaskID(parent) { items.append(.composer(parent: parent)) }
        }
        var currentRoot: String?
        for row in rows {
            if row.depth == 0 {
                if let root = currentRoot { composerAfter(root) }
                currentRoot = row.task.id
                items.append(.task(row: row, subtasks: children[row.task.id]?.count ?? 0, siblings: roots))
            } else if expandedID != nil && row.task.parent == expandedID {
                items.append(.task(row: row, subtasks: 0, siblings: children[row.task.parent ?? ""] ?? []))
            }
        }
        if let root = currentRoot { composerAfter(root) }
        return items
    }

    private func taskRow(_ row: (task: GTask, depth: Int), subtasks: Int, siblings: [String], listID: String) -> some View {
        let id = row.task.id
        let edge: Edge? = {
            guard let dragging, dropTarget == id, dragging != id,
                  let from = siblings.firstIndex(of: dragging), let to = siblings.firstIndex(of: id) else { return nil }
            return from < to ? .bottom : .top
        }()
        return TaskRow(task: row.task, depth: row.depth, listID: listID, editing: $editing, dark: dark,
                       subtaskCount: subtasks, isCollapsed: expandedID != id, dropEdge: edge,
                       toggleCollapse: subtasks > 0 ? { withAnimation(.easeOut(duration: 0.15)) { expandedID = expandedID == id ? nil : id } } : nil,
                       addSubtask: { expandedID = id; editing = Self.subtaskID(id) },
                       dragStarted: { dragging = id.hasPrefix("local-") ? nil : id })
            .onDrop(of: [.text], delegate: TaskDropDelegate(target: id, siblings: siblings, dragging: $dragging,
                                                            dropTarget: $dropTarget) { moving in
                guard let task = service.pending[listID]?.first(where: { $0.id == moving }) else { return }
                service.move(task, onto: id, siblings: siblings, parent: row.depth == 0 ? nil : row.task.parent,
                             listID: listID)
            })
    }

    private var emptyState: some View {
        Button { editing = Self.newTaskID } label: {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.circle").font(.system(size: 22)).foregroundStyle(accent).accessibilityHidden(true)
                Text(tx("All done", "Todo listo")).font(.system(size: 13, weight: .medium))
                Text(tx("Click + to add a task.", "Toca + para añadir una tarea."))
                    .font(.system(size: 11)).flyoutTertiary()
            }
            .frame(maxWidth: .infinity).padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
    }

    @ViewBuilder private func completedSection(listID: String) -> some View {
        let done = service.completed[listID]
        VStack(alignment: .leading, spacing: 4) {
            Button {
                showCompleted.toggle()
                if showCompleted && done == nil { service.loadCompleted(listID) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(showCompleted ? 90 : 0))
                    Text(tx("Completed", "Completadas"))
                    if let done, !done.isEmpty { Text(String(done.count)).monospacedDigit() }
                }
                .font(.system(size: 11.5, weight: .medium)).flyoutSecondary()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            if showCompleted {
                if let done {
                    let incomplete = service.incompleteCompleted.contains(listID)
                    if incomplete { incompleteLine }
                    if done.isEmpty && incomplete {
                        EmptyView()
                    } else if done.isEmpty {
                        Text(tx("Nothing completed in the last two weeks.", "Nada completado en las últimas dos semanas."))
                            .font(.system(size: 11)).flyoutTertiary()
                    } else {
                        let rows = TasksLogic.completedRows(done, pending: service.pending[listID] ?? [])
                        ScrollView {
                            VStack(spacing: 1) {
                                ForEach(rows, id: \.task.id) { row in
                                    TaskRow(task: row.task, depth: row.depth, parentTitle: row.parentTitle,
                                            listID: listID, editing: $editing, dark: dark, dragStarted: { dragging = nil })
                                }
                            }
                        }
                        .frame(height: min(170, CGFloat(rows.count) * 32 + CGFloat(rows.filter { $0.parentTitle != nil }.count) * 14))
                    }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var incompleteLine: some View {
        noticeLine(tx("Incomplete list: some tasks may be missing.", "Lista incompleta: pueden faltar tareas."), dismiss: nil)
    }

    private func noticeLine(_ text: String, dismiss: (() -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusColor.color(.attention, dark: dark))
            Text(text).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.plainPointer).flyoutSecondary().help(tx("Dismiss", "Cerrar"))
            }
        }
        .padding(8).flyoutSection()
    }

    private func message(_ icon: String, _ title: String, _ subtitle: String? = nil) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 21)).flyoutSecondary().accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.center)
            if let subtitle {
                Text(subtitle).font(.system(size: 11)).flyoutTertiary().multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity).padding(12).flyoutSection()
    }

    private func iconButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).flyoutSecondary().help(label).accessibilityLabel(label)
    }
}

// MARK: - Dates

/// The due chip shown on a row: "Today", "Tomorrow", "Wed 2", "Overdue · 25 Nov".
private struct TaskDueChip: View {
    let task: GTask
    let dark: Bool
    @Environment(\.themeAccent) private var accent

    var body: some View {
        let calendar = TaskDay.localCalendar()
        let today = TaskDay(date: Date(), calendar: calendar)
        let bucket = TasksLogic.bucket(task.dueDay, today: today, calendar: calendar)
        if let label = TasksText.dueLabel(task.dueDay, today: today, calendar: calendar, spanish: tx("en", "es") == "es") {
            let color: Color = task.isCompleted ? FlyoutStyle.tertiary(dark: dark)
                : bucket == .overdue ? StatusColor.color(.critical, dark: dark)
                : bucket == .today ? accent : FlyoutStyle.secondary(dark: dark)
            Text(label)
                .font(.system(size: 10.5, weight: bucket == .overdue || bucket == .today ? .semibold : .medium))
                .foregroundStyle(color)
                .padding(.horizontal, 6).frame(height: 17)
                .background(Capsule().fill(color.opacity(0.12)))
                .lineLimit(1).fixedSize()
        }
    }
}

/// A small capsule button with an icon and a label, used in the task editor's toolbar.
private struct TaskPill: View {
    let icon: String
    let title: String
    var active = false
    var prominent = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeAccent) private var accent
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                if !title.isEmpty { Text(title).lineLimit(1) }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(prominent ? Color.white : active ? accent : Color.primary.opacity(0.75))
            .padding(.horizontal, title.isEmpty ? 7 : 9).frame(height: 24)
            .background(Capsule().fill(prominent ? accent
                                       : active ? accent.opacity(hover ? 0.22 : 0.15)
                                       : Color.primary.opacity(hover ? 0.12 : 0.07)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plainPointer)
        .fixedSize()
        .onHover { hover = $0 }
    }
}

/// The date button. It opens a small floating picker: Today, Tomorrow, a calendar for any day, and Remove.
private struct TaskDateButton: View {
    let day: TaskDay?
    /// Opens the picker as soon as it shows (Choose Date… in the right-click menu).
    var startOpen = false
    let pick: (TaskDay?) -> Void
    @State private var open = false

    var body: some View {
        let calendar = TaskDay.localCalendar()
        let today = TaskDay(date: Date(), calendar: calendar)
        let label = TasksText.dueLabel(day, today: today, calendar: calendar, spanish: tx("en", "es") == "es")
        TaskPill(icon: "calendar", title: label ?? tx("Date", "Fecha"), active: day != nil) { open.toggle() }
            .popover(isPresented: $open, arrowEdge: .bottom) {
                TaskDatePicker(day: day) { value in
                    pick(value)
                    open = false
                }
            }
            .help(tx("Due date", "Fecha"))
            .onAppear {
                guard startOpen else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    open = true
                }
            }
    }
}

private struct TaskDatePicker: View {
    let day: TaskDay?
    let pick: (TaskDay?) -> Void

    var body: some View {
        let calendar = TaskDay.localCalendar()
        let today = TaskDay(date: Date(), calendar: calendar)
        let tomorrow = today.adding(days: 1, calendar: calendar) ?? today
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                TaskPill(icon: "sun.max", title: tx("Today", "Hoy"), active: day == today) { pick(today) }
                TaskPill(icon: "sunrise", title: tx("Tomorrow", "Mañana"), active: day == tomorrow) { pick(tomorrow) }
                Spacer(minLength: 0)
                if day != nil {
                    TaskPill(icon: "xmark", title: tx("Remove", "Quitar")) { pick(nil) }
                        .help(tx("Remove date", "Quitar fecha"))
                }
            }
            TaskMonthCalendar(selected: day, today: today) { pick($0) }
        }
        .padding(12)
        .frame(width: 260)
    }
}

/// A month grid drawn by Cala: full width, no focus ring, today ringed, the chosen day filled.
private struct TaskMonthCalendar: View {
    let selected: TaskDay?
    let today: TaskDay
    let pick: (TaskDay) -> Void
    @Environment(\.themeAccent) private var accent
    @State private var month: Date

    init(selected: TaskDay?, today: TaskDay, pick: @escaping (TaskDay) -> Void) {
        self.selected = selected
        self.today = today
        self.pick = pick
        let calendar = TaskDay.localCalendar()
        let base = (selected ?? today).date(in: calendar) ?? Date()
        _month = State(initialValue: calendar.date(from: calendar.dateComponents([.year, .month], from: base)) ?? base)
    }

    var body: some View {
        let calendar = TaskDay.localCalendar()
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
        VStack(spacing: 6) {
            HStack {
                Text(monthTitle).font(.system(size: 13, weight: .semibold))
                Spacer()
                arrow("chevron.left", tx("Previous month", "Mes anterior"), -1)
                arrow("chevron.right", tx("Next month", "Mes siguiente"), 1)
            }
            .padding(.horizontal, 4)
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(Array(weekdaySymbols.enumerated()), id: \.offset) { _, symbol in
                    Text(symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                        .frame(height: 18)
                }
                ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                    if let cell { dayButton(cell, calendar: calendar) } else { Color.clear.frame(height: 30) }
                }
            }
        }
    }

    private func dayButton(_ day: TaskDay, calendar: Calendar) -> some View {
        let isSelected = day == selected
        let isToday = day == today
        let past = (day.days(from: today, calendar: calendar) ?? 0) < 0
        return Button { pick(day) } label: {
            Text(String(day.day))
                .font(.system(size: 12, weight: isSelected || isToday ? .semibold : .regular)).monospacedDigit()
                .foregroundStyle(isSelected ? Color.white : isToday ? accent : past ? Color.secondary : Color.primary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(isSelected ? accent : Color.clear))
                .overlay(Circle().strokeBorder(accent.opacity(isToday && !isSelected ? 0.8 : 0), lineWidth: 1.2))
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(TaskDayButtonStyle())
        .accessibilityLabel(accessibleDate(day))
    }

    private func arrow(_ icon: String, _ label: String, _ step: Int) -> some View {
        Button {
            month = TaskDay.localCalendar().date(byAdding: .month, value: step, to: month) ?? month
        } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).foregroundStyle(.secondary)
        .help(label).accessibilityLabel(label)
    }

    private var monthTitle: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: tx("en", "es"))
        f.calendar = TaskDay.localCalendar()
        f.timeZone = f.calendar.timeZone
        f.setLocalizedDateFormatFromTemplate("MMMMy")
        let text = f.string(from: month)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Short weekday letters starting on the user's first weekday.
    private var weekdaySymbols: [String] {
        var calendar = TaskDay.localCalendar()
        calendar.locale = Locale(identifier: tx("en", "es"))
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let first = TaskDay.localCalendar().firstWeekday - 1
        return Array(symbols[first...] + symbols[..<first])
    }

    /// The month's days, padded with nils so the first day sits under its weekday.
    private var cells: [TaskDay?] {
        let calendar = TaskDay.localCalendar()
        guard let range = calendar.range(of: .day, in: .month, for: month) else { return [] }
        let weekday = calendar.component(.weekday, from: month)
        let lead = (weekday - calendar.firstWeekday + 7) % 7
        let first = TaskDay(date: month, calendar: calendar)
        let days = (0..<range.count).map { offset in first.adding(days: offset, calendar: calendar) }
        return Array(repeating: nil, count: lead) + days
    }

    private func accessibleDate(_ day: TaskDay) -> String {
        guard let date = day.date(in: TaskDay.localCalendar()) else { return String(day.day) }
        let f = DateFormatter()
        f.locale = Locale(identifier: tx("en", "es"))
        f.calendar = TaskDay.localCalendar()
        f.timeZone = f.calendar.timeZone
        f.dateStyle = .full
        return f.string(from: date)
    }
}

private struct TaskDayButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0)).frame(width: 28, height: 28))
            .pointerOnHover()
    }
}

private enum TaskField { case title, notes }

/// Drop onto a sibling task: shows the drop line while hovering and moves the task on release.
private struct TaskDropDelegate: DropDelegate {
    let target: String
    let siblings: [String]
    @Binding var dragging: String?
    @Binding var dropTarget: String?
    let move: (String) -> Void

    private var valid: Bool {
        guard let dragging else { return false }
        return dragging != target && siblings.contains(dragging)
    }

    func validateDrop(info: DropInfo) -> Bool { valid }
    func dropEntered(info: DropInfo) { if valid { dropTarget = target } }
    func dropExited(info: DropInfo) { if dropTarget == target { dropTarget = nil } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: valid ? .move : .forbidden) }

    func performDrop(info: DropInfo) -> Bool {
        defer { dragging = nil; dropTarget = nil }
        guard valid, let dragging else { return false }
        move(dragging)
        return true
    }
}

/// The details box: a real text editor, so Return starts a new line. It grows with the text up to 8 lines.
private struct TaskDetailsEditor: View {
    @Binding var text: String
    var focus: FocusState<TaskField?>.Binding

    var body: some View {
        Text(text.isEmpty ? " " : text + " ")
            .font(.system(size: 12))
            .lineLimit(1...8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(0)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(tx("Add details", "Añadir detalles")).font(.system(size: 12)).foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                TextEditor(text: $text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.never)
                    .padding(.horizontal, -5)
                    .focused(focus, equals: .notes)
            }
            .accessibilityLabel(tx("Details", "Detalles"))
    }
}

/// A new task or subtask. Return in the title adds it and leaves the field ready for the next one; Esc closes.
private struct TaskComposer: View {
    let location: TaskDraftLocation
    let dark: Bool
    let close: () -> Void
    @ObservedObject private var service = TasksService.shared
    @State private var draft = TaskComposerDraft()
    @State private var showNotes = false
    @State private var appeared = false
    @FocusState private var focus: TaskField?

    private var parent: String? { location.itemID }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "circle").font(.system(size: 15))
                .foregroundStyle(FlyoutStyle.tertiary(dark: dark)).frame(width: 18, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                TextField(parent == nil ? tx("New task", "Nueva tarea") : tx("New subtask", "Nueva subtarea"), text: $draft.title)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .focused($focus, equals: .title)
                    .onSubmit(save)
                if showNotes { TaskDetailsEditor(text: $draft.notes, focus: $focus) }
                HStack(spacing: 6) {
                    TaskDateButton(day: draft.day) { draft.day = $0 }
                    if !showNotes {
                        // A subtask's field is indented, so there the button keeps only its icon to fit.
                        TaskPill(icon: "text.alignleft", title: parent == nil ? tx("Details", "Detalles") : "") {
                            showNotes = true
                            focus = .notes
                        }
                        .help(tx("Add details", "Añadir detalles"))
                    }
                    Spacer(minLength: 4)
                    TaskPill(icon: "xmark", title: "", action: cancel)
                        .help(tx("Cancel (Esc)", "Cancelar (Esc)")).accessibilityLabel(tx("Cancel", "Cancelar"))
                    TaskPill(icon: "plus", title: tx("Add", "Añadir"), prominent: true, action: save)
                        .opacity(TasksLogic.cleanTitle(draft.title) == nil ? 0.45 : 1)
                        .disabled(TasksLogic.cleanTitle(draft.title) == nil)
                }
            }
        }
        .padding(.vertical, 9).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.05)))
        .onExitCommand(perform: cancel)
        .onChange(of: service.composerDrafts[location]?.count) { _, _ in restore() }
        .onDisappear {
            appeared = false
            if draft.keptOnClose { service.keepComposerDraft(draft, at: location, first: true) }
            draft = TaskComposerDraft()
            showNotes = false
        }
        .onAppear {
            appeared = true
            restore()
            focus = .title
            // Opened from a task being edited, that task's field still holds focus for a moment; take it after.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                focus = .title
            }
        }
    }

    private func save() {
        guard service.add(draft, at: location) else { return }
        draft = TaskComposerDraft()
        showNotes = false
        restore()
        focus = .title
    }

    private func restore() {
        if appeared, let next = service.takeComposerDraft(at: location, ifEmpty: draft) {
            draft = next
            showNotes = !next.notes.isEmpty
        }
    }

    private func cancel() {
        draft = TaskComposerDraft()
        close()
    }
}

/// One task. Closed, it shows the title and a due chip. Click it to open it in place: title, details,
/// date, subtask and delete. It saves on Return in the title, Done, another task or closing the panel; Esc discards.
private struct TaskRow: View {
    let task: GTask
    let depth: Int
    var parentTitle: String? = nil
    let listID: String
    @Binding var editing: String?
    let dark: Bool
    var subtaskCount = 0
    var isCollapsed = false
    /// Where the drop line shows while another task is dragged over this one.
    var dropEdge: Edge? = nil
    var toggleCollapse: (() -> Void)? = nil
    var addSubtask: (() -> Void)? = nil
    /// Set for pending tasks: the closed row can be dragged to reorder.
    var dragStarted: (() -> Void)? = nil
    @ObservedObject private var service = TasksService.shared
    @Environment(\.themeAccent) private var accent
    @State private var hover = false
    @State private var title = ""
    @State private var notes = ""
    @State private var base = TaskText(title: "", notes: "")
    @State private var editLocation: TaskDraftLocation?
    /// The text of a failed edit, back in the editor. Untouched, it is sent only with Return or Done.
    @State private var recovered: TaskText?
    @State private var settled = true
    @State private var pickDate = false
    @FocusState private var focus: TaskField?

    private var local: Bool { task.id.hasPrefix("local-") }
    private var isOpen: Bool { editing == task.id }
    private var canHaveSubtasks: Bool { depth == 0 && task.parent == nil }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Button { service.toggle(task, listID: listID) } label: {
                Image(systemName: task.isCompleted ? "checkmark.circle.fill" : (hover && !isOpen ? "checkmark.circle" : "circle"))
                    .font(.system(size: depth > 0 ? 13 : 15))
                    .foregroundStyle(task.isCompleted || (hover && !isOpen) ? accent : FlyoutStyle.tertiary(dark: dark))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            .disabled(local)
            .help(task.isCompleted ? tx("Mark as not done", "Marcar como pendiente") : tx("Mark as done", "Marcar como hecha"))
            .accessibilityLabel(task.isCompleted ? tx("Mark as not done", "Marcar como pendiente") : tx("Mark as done", "Marcar como hecha"))
            if isOpen { editor } else { summary }
        }
        .padding(.leading, CGFloat(depth) * 26)
        .padding(.vertical, isOpen ? 9 : 6).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(isOpen || hover ? 0.05 : 0)))
        .overlay(alignment: dropEdge == .top ? .top : .bottom) {
            if dropEdge != nil {
                Capsule().fill(accent).frame(height: 2)
                    .padding(.leading, CGFloat(depth) * 26 + 8)
                    .offset(y: dropEdge == .top ? -1 : 1)
                    .allowsHitTesting(false)
            }
        }
        .onHover { hover = $0 }
        .onChange(of: editing) { old, new in
            if old == task.id && new != task.id { commit() }
        }
        .onDisappear { commit() }
        .accessibilityElement(children: .contain)
        .widgetContextMenu(enabled: !isOpen && !task.isCompleted && !local, contextMenu)
    }

    private var summary: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(task.displayTitle.isEmpty ? tx("(No title)", "(Sin título)") : task.displayTitle)
                    .font(.system(size: depth > 0 ? 12.5 : 13))
                    .strikethrough(task.isCompleted)
                    .foregroundStyle(task.isCompleted ? FlyoutStyle.tertiary(dark: dark) : .primary)
                    .lineLimit(2)
                    .opacity(local ? 0.55 : 1)
                if let parentTitle {
                    Label(parentTitle, systemImage: "arrow.turn.down.right")
                        .font(.system(size: 10.5)).flyoutTertiary().lineLimit(1)
                }
            }
            if task.trimmedNotes != nil {
                Image(systemName: "text.alignleft").font(.system(size: 9.5)).flyoutTertiary()
                    .help(tx("Has details", "Tiene detalles"))
            }
            Spacer(minLength: 4)
            TaskDueChip(task: task, dark: dark)
            if let toggleCollapse, subtaskCount > 0 {
                Button(action: toggleCollapse) {
                    HStack(spacing: 3) {
                        Text(String(subtaskCount)).monospacedDigit()
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                            .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(FlyoutStyle.secondary(dark: dark))
                    .padding(.horizontal, 6).frame(height: 17)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plainPointer)
                .help(isCollapsed ? tx("Show subtasks", "Mostrar subtareas") : tx("Hide subtasks", "Ocultar subtareas"))
                .accessibilityLabel(isCollapsed ? tx("Show \(subtaskCount) subtasks", "Mostrar \(subtaskCount) subtareas")
                                                : tx("Hide \(subtaskCount) subtasks", "Ocultar \(subtaskCount) subtareas"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .pointerOnHover()
        .onDrag {
            dragStarted?()
            return NSItemProvider(object: task.id as NSString)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(tx("Title", "Título"), text: $title)
                .textFieldStyle(.plain).font(.system(size: 13, weight: .medium))
                .focused($focus, equals: .title)
                .onSubmit(finish)
            TaskDetailsEditor(text: $notes, focus: $focus)
            HStack(spacing: 6) {
                TaskDateButton(day: task.dueDay, startOpen: pickDate) { service.setDue(task, $0, listID: listID) }
                    .onAppear { pickDate = false }
                if canHaveSubtasks {
                    TaskPill(icon: "plus", title: tx("Subtask", "Subtarea")) {
                        if let addSubtask { addSubtask() } else { editing = TasksPane.subtaskID(task.id) }
                    }
                        .help(tx("Add a subtask", "Añadir una subtarea"))
                }
                Spacer(minLength: 4)
                Menu {
                    if let link = task.webViewLink, let url = URL(string: link) {
                        Button(tx("Open in Google Tasks", "Abrir en Google Tasks")) {
                            NotificationCenter.default.post(name: .flyoutHide, object: nil)
                            NSWorkspace.shared.open(url)
                        }
                        Divider()
                    }
                    Button(tx("Delete Task", "Eliminar tarea"), role: .destructive) {
                        settled = true
                        editing = nil
                        service.delete(task, listID: listID)
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .tint(FlyoutStyle.secondary(dark: dark))
                .help(tx("More", "Más"))
                .accessibilityLabel(tx("More actions", "Más acciones"))
                TaskPill(icon: "checkmark", title: tx("Done", "Listo"), prominent: true, action: finish)
            }
        }
        .onExitCommand(perform: discard)
        .onAppear { focus = .title }
    }

    /// The right-click menu of a pending task.
    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let calendar = TaskDay.localCalendar()
        let today = TaskDay(date: Date(), calendar: calendar)
        if canHaveSubtasks {
            menu.addItem(BlockItem(tx("Add Subtask", "Añadir subtarea")) {
                if let addSubtask { addSubtask() } else { editing = TasksPane.subtaskID(task.id) }
            })
        }
        let date = NSMenu()
        date.addItem(BlockItem(tx("Today", "Hoy")) { service.setDue(task, today, listID: listID) })
        date.addItem(BlockItem(tx("Tomorrow", "Mañana")) {
            service.setDue(task, today.adding(days: 1, calendar: calendar), listID: listID)
        })
        date.addItem(BlockItem(tx("Choose Date…", "Elegir fecha…")) {
            pickDate = true
            open()
        })
        if task.dueDay != nil {
            date.addItem(.separator())
            date.addItem(BlockItem(tx("Remove Date", "Quitar fecha")) { service.setDue(task, nil, listID: listID) })
        }
        let dateItem = NSMenuItem(title: tx("Date", "Fecha"), action: nil, keyEquivalent: "")
        dateItem.submenu = date
        menu.addItem(dateItem)
        menu.addItem(BlockItem(tx("Edit", "Editar"), open))
        if let link = task.webViewLink, let url = URL(string: link) {
            menu.addItem(BlockItem(tx("Open in Google Tasks", "Abrir en Google Tasks")) {
                NotificationCenter.default.post(name: .flyoutHide, object: nil)
                NSWorkspace.shared.open(url)
            })
        }
        menu.addItem(.separator())
        let delete = BlockItem(tx("Delete Task", "Eliminar tarea")) { service.delete(task, listID: listID) }
        delete.attributedTitle = NSAttributedString(string: delete.title, attributes: [.foregroundColor: NSColor.systemRed])
        menu.addItem(delete)
        return menu
    }

    private func open() {
        guard !task.isCompleted, !local else { return }
        base = TaskText(task)
        let location = TaskDraftLocation(account: service.email ?? "", listID: listID, itemID: task.id)
        editLocation = location
        let saved = service.takeEditDraft(at: location)
        let text = saved?.restored(over: base) ?? base
        title = text.title
        notes = text.notes
        recovered = saved == nil ? nil : text
        settled = false
        editing = task.id
    }

    /// Saves once per edit: the title (an empty one keeps the old title) and the details.
    private func commit(explicit: Bool = false) {
        guard !settled, let editLocation else { return }
        settled = true
        let draft = TaskEditDraft(base: base, text: TaskText(title: title, notes: notes))
        if draft.text == recovered && !explicit { service.keepEditDraft(draft, at: editLocation, first: true) }
        else { service.editText(task, draft: draft, at: editLocation) }
    }

    private func finish() {
        commit(explicit: true)
        editing = nil
    }

    private func discard() {
        settled = true
        editing = nil
    }
}

// MARK: - Settings → Integrations → Tasks

struct TasksSettingsPane: View {
    @ObservedObject var service: TasksService
    @State private var newList = ""
    @State private var submittingList = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SectionTitle(text: tx("Account", "Cuenta"))
            Card {
                accountRow
                if service.accessRemains {
                    RowDivider()
                    SettingRow(title: tx("Google may still keep Cala’s access", "Google podría conservar el acceso de Cala"),
                               caption: tx("The account is no longer on this Mac. You can remove Cala’s access from your Google Account.",
                                           "La cuenta ya no está en este Mac. Puedes quitar el acceso de Cala desde tu cuenta de Google.")) { EmptyView() }
                }
            }
            if service.hasAccount && service.phase == .connected {
                SectionTitle(text: tx("Lists shown in Cala", "Listas que muestra Cala"))
                Card {
                    if let problem = service.syncProblem {
                        SettingRow(title: problem.message) { EmptyView() }
                    }
                    if let notice = service.notice {
                        SettingRow(title: notice) { EmptyView() }
                    }
                    if service.lists.isEmpty && service.syncProblem == nil {
                        SettingRow(title: service.syncing ? tx("Loading lists…", "Cargando listas…")
                                                          : tx("No lists yet.", "Aún no hay listas.")) { EmptyView() }
                    }
                    ForEach(Array(service.lists.enumerated()), id: \.element.id) { index, list in
                        if index > 0 { RowDivider() }
                        SettingRow(title: list.title) {
                            Toggle(list.title, isOn: Binding(get: { service.shownListIDs.contains(list.id) },
                                                             set: { service.setShown(list.id, $0) }))
                                .labelsHidden().toggleStyle(.switch)
                        }
                    }
                    RowDivider()
                    SettingRow(title: tx("New list", "Nueva lista"),
                               caption: tx("Group tasks by topic: Personal, Work, Shopping…",
                                           "Agrupa tareas por tema: Personal, Trabajo, Compras…")) {
                        HStack(spacing: 8) {
                            TextField(tx("Name", "Nombre"), text: $newList).frame(width: 160)
                                .onSubmit(create)
                            Button(tx("Create", "Crear"), action: create)
                                .disabled(submittingList || TasksLogic.cleanTitle(newList) == nil)
                        }
                    }
                }
                Text(tx("Only the lists you turn on appear in the tray. Each list is a topic and syncs with Google Tasks on Android, iPhone, Gmail and Google Calendar.",
                        "Solo las listas activadas aparecen en la bandeja. Cada lista es un tema y se sincroniza con Google Tasks en Android, iPhone, Gmail y Google Calendar."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { service.refreshForSettings() }
        .onDisappear { service.accessNoticeSeen() }
    }

    private func create() {
        guard !submittingList, TasksLogic.cleanTitle(newList) != nil else { return }
        let submitted = newList
        submittingList = true
        Task {
            defer { submittingList = false }
            if await service.createList(submitted), newList == submitted { newList = "" }
        }
    }

    @ViewBuilder private var accountRow: some View {
        switch service.phase {
        case .unavailable:
            SettingRow(title: tx("Not available in this build", "No disponible en esta compilación"),
                       caption: tx("This copy of Cala was built without Google credentials.",
                                   "Esta copia de Cala se compiló sin las credenciales de Google.")) { EmptyView() }
        case .disconnected:
            SettingRow(title: tx("Google Tasks", "Google Tasks"),
                       caption: service.connectError ?? tx("Your browser opens to sign in with Google. Cala stores the sign-in in the Keychain and talks only to Google.",
                                                           "Se abre tu navegador para iniciar sesión con Google. Cala guarda el acceso en el Llavero y solo habla con Google.")) {
                Button(tx("Connect with Google…", "Conectar con Google…")) { service.connect() }
            }
        case .connecting:
            SettingRow(title: tx("Waiting for Google…", "Esperando a Google…"),
                       caption: tx("Finish signing in in your browser. If Google says the app isn’t verified, choose Continue.",
                                   "Termina de iniciar sesión en tu navegador. Si Google dice que la app no está verificada, elige Continuar.")) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Button(tx("Cancel", "Cancelar")) { service.cancelConnect() }
                }
            }
        case .connected, .needsSignIn:
            SettingRow(title: service.email ?? "",
                       caption: service.connectError ?? (service.phase == .needsSignIn
                           ? tx("Google ended Cala’s access. Sign in again to keep syncing.",
                                                         "Google cerró el acceso de Cala. Vuelve a iniciar sesión para seguir sincronizando.")
                           : lastSyncCaption)) {
                HStack(spacing: 8) {
                    if service.phase == .needsSignIn {
                        Button(tx("Sign In Again…", "Volver a iniciar sesión…")) { service.connect() }
                    }
                    Button(tx("Disconnect", "Desconectar"), role: .destructive) { service.disconnect() }
                }
                .disabled(service.disconnecting)
            }
        }
    }

    private var lastSyncCaption: String {
        guard let date = service.lastSync else { return tx("Connected", "Conectada") }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: tx("en", "es"))
        return tx("Synced \(f.localizedString(for: date, relativeTo: Date()))", "Sincronizada \(f.localizedString(for: date, relativeTo: Date()))")
    }
}

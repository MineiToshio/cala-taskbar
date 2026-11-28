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
                    .font(.system(size: 9.5, weight: .medium)).monospacedDigit().lineLimit(1)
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

struct TasksPane: View {
    let availableHeight: CGFloat
    @ObservedObject private var service = TasksService.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeAccent) private var accent
    @State private var draft = ""
    @State private var draftDue: TaskDueChoice = .none
    @State private var showCompleted = false
    @State private var editing: String?
    @State private var newList = ""
    @State private var creatingList = false
    @FocusState private var addFocused: Bool
    @FocusState private var newListFocused: Bool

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
        .onChange(of: service.currentListID) { _, _ in showCompleted = false; editing = nil }
        .onDisappear { service.panelClosed(); editing = nil }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { _ in
            NotificationCenter.default.post(name: .flyoutRefit, object: nil)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            TasksAppIcon()
            Text(tx("Tasks", "Tareas")).font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
            let count = service.attentionCount
            if count > 0 {
                Text(tx("\(count) for today", "\(count) para hoy"))
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .padding(.horizontal, 7).frame(height: 18)
                    .background(Capsule().fill(accent.opacity(0.16)))
                    .fixedSize()
            }
            Spacer(minLength: 4)
            if service.syncing { ProgressView().controlSize(.mini) }
            if service.phase == .connected {
                iconButton("arrow.clockwise", tx("Refresh", "Actualizar")) { service.refresh(force: true) }
            }
            iconButton("gearshape", tx("Tasks Settings", "Configuración de tareas"), action: tasksOpenSettings)
        }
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
        }
    }

    private var newListField: some View {
        HStack(spacing: 6) {
            Image(systemName: "plus").flyoutSecondary().accessibilityHidden(true)
            TextField(tx("New list (e.g. Work)", "Nueva lista (p. ej. Trabajo)"), text: $newList)
                .textFieldStyle(.plain).font(.system(size: 12))
                .focused($newListFocused)
                .onSubmit { service.createList(newList); newList = ""; creatingList = false }
                .onExitCommand { newList = ""; creatingList = false }
        }
        .padding(7).flyoutSection()
    }

    // MARK: Lists, add field, tasks

    private var tasksBody: some View {
        let lists = service.shownLists
        let listID = service.currentListID ?? lists[0].id
        let rows = TasksLogic.ordered(service.pending[listID] ?? [])
        let rowHeight: CGFloat = 40
        let listHeight = min(max(80, availableHeight - 230), max(56, CGFloat(rows.count) * rowHeight))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) { ForEach(lists) { chip($0, selected: $0.id == listID) } }
                }
                .scrollIndicators(.hidden)
                listsMenu
            }
            if creatingList { newListField }
            addField(listID: listID)
            if let notice = service.notice {
                noticeLine(notice) { service.notice = nil }
            } else if let problem = service.syncProblem {
                noticeLine(problem.message, dismiss: nil)
            }
            Divider()
            if rows.isEmpty {
                if service.loadingLists.contains(listID) && service.pending[listID] == nil {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 56)
                } else {
                    message("checkmark.circle", tx("Nothing pending", "Nada pendiente"),
                            tx("Add a task above, or from Google Tasks on your phone.",
                               "Añade una tarea arriba o desde Google Tasks en tu celular."))
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows, id: \.task.id) { row in
                            TaskRow(task: row.task, depth: row.depth, listID: listID, editing: $editing, dark: dark)
                        }
                    }
                }
                .frame(height: listHeight)
            }
            completedSection(listID: listID)
            Divider()
            Row(icon: "arrow.up.forward.app", title: tx("Open Google Tasks", "Abrir Google Tasks")) {
                NotificationCenter.default.post(name: .flyoutHide, object: nil)
                NSWorkspace.shared.open(URL(string: "https://tasks.google.com/")!)
            }
        }
    }

    /// Show or hide lists and create one, without leaving the panel.
    private var listsMenu: some View {
        Menu {
            Section(tx("Lists shown in Cala", "Listas que muestra Cala")) {
                ForEach(service.lists) { list in
                    let shown = service.shownListIDs.contains(list.id)
                    Button {
                        // The last shown list stays: hiding it would leave the panel with nothing to show.
                        if !(shown && service.shownListIDs.count == 1) { service.setShown(list.id, !shown) }
                    } label: {
                        if shown { Label(list.title, systemImage: "checkmark") } else { Text(list.title) }
                    }
                }
            }
            Divider()
            Button(tx("New list…", "Nueva lista…")) { creatingList = true; newListFocused = true }
        } label: {
            Image(systemName: "list.bullet").font(.system(size: 12, weight: .medium)).frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .tint(FlyoutStyle.secondary(dark: dark))
        .help(tx("Choose lists", "Elegir listas"))
        .accessibilityLabel(tx("Choose lists", "Elegir listas"))
    }

    private func chip(_ list: GTaskList, selected: Bool) -> some View {
        let count = TasksLogic.ordered(service.pending[list.id] ?? []).count
        return Button {
            service.selectedListID = list.id
            showCompleted = false
            editing = nil
        } label: {
            HStack(spacing: 5) {
                Text(list.title).lineLimit(1)
                if count > 0 { Text(String(count)).monospacedDigit().opacity(0.7) }
            }
            .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 9).frame(height: 24)
            .background(Capsule().fill(selected ? accent.opacity(0.18) : Color.primary.opacity(0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func addField(listID: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "plus.circle").flyoutSecondary().accessibilityHidden(true)
            TextField(tx("Add a task", "Añadir una tarea"), text: $draft)
                .textFieldStyle(.plain).font(.system(size: 12.5))
                .focused($addFocused)
                .onSubmit {
                    let calendar = Calendar.current
                    let today = TaskDay(date: Date(), calendar: calendar)
                    service.add(title: draft, due: draftDue.day(today: today, calendar: calendar), listID: listID)
                    draft = ""
                    draftDue = .none
                    addFocused = true
                }
            Menu {
                ForEach(TaskDueChoice.allCases, id: \.self) { choice in
                    Button { draftDue = choice } label: {
                        if choice == draftDue { Label(dueChoiceTitle(choice), systemImage: "checkmark") }
                        else { Text(dueChoiceTitle(choice)) }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "calendar")
                    if draftDue != .none { Text(dueChoiceTitle(draftDue)) }
                }
                .font(.system(size: 11.5))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(draftDue == .none ? FlyoutStyle.secondary(dark: dark) : accent)
            .help(tx("Due date", "Fecha"))
            .accessibilityLabel(tx("Due date", "Fecha"))
        }
        .padding(7).flyoutSection()
    }

    @ViewBuilder private func completedSection(listID: String) -> some View {
        let done = service.completed[listID]
        VStack(alignment: .leading, spacing: 4) {
            Button {
                showCompleted.toggle()
                if showCompleted && done == nil { service.loadCompleted(listID) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showCompleted ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    Text(tx("Completed", "Completadas"))
                    if let done, !done.isEmpty { Text(String(done.count)).monospacedDigit() }
                }
                .font(.system(size: 11.5, weight: .medium)).flyoutSecondary()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showCompleted {
                if let done {
                    if done.isEmpty {
                        Text(tx("Nothing completed in the last two weeks.", "Nada completado en las últimas dos semanas."))
                            .font(.system(size: 11)).flyoutTertiary()
                    } else {
                        ScrollView {
                            VStack(spacing: 0) {
                                ForEach(done) { task in
                                    TaskRow(task: task, depth: 0, listID: listID, editing: $editing, dark: dark)
                                }
                            }
                        }
                        .frame(height: min(160, CGFloat(done.count) * 34))
                    }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func noticeLine(_ text: String, dismiss: (() -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusColor.color(.attention, dark: dark))
            Text(text).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.plain).flyoutSecondary().help(tx("Dismiss", "Cerrar"))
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
        .buttonStyle(.plain).flyoutSecondary().help(label).accessibilityLabel(label)
    }
}

func dueChoiceTitle(_ choice: TaskDueChoice) -> String {
    switch choice {
    case .today: tx("Today", "Hoy")
    case .tomorrow: tx("Tomorrow", "Mañana")
    case .nextWeek: tx("Next week", "Próxima semana")
    case .none: tx("No date", "Sin fecha")
    }
}

private struct TaskRow: View {
    let task: GTask
    let depth: Int
    let listID: String
    @Binding var editing: String?
    let dark: Bool
    @ObservedObject private var service = TasksService.shared
    @Environment(\.themeAccent) private var accent
    @State private var hover = false
    @State private var title = ""
    @FocusState private var focused: Bool

    var body: some View {
        let calendar = Calendar.current
        let today = TaskDay(date: Date(), calendar: calendar)
        let due = task.dueDay
        let bucket = TasksLogic.bucket(due, today: today, calendar: calendar)
        let label = TasksText.dueLabel(due, today: today, calendar: calendar, spanish: tx("en", "es") == "es")
        let local = task.id.hasPrefix("local-")
        HStack(alignment: .top, spacing: 8) {
            Button { service.toggle(task, listID: listID) } label: {
                Image(systemName: task.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(task.isCompleted ? accent : FlyoutStyle.secondary(dark: dark))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(local)
            .help(task.isCompleted ? tx("Mark as not done", "Marcar como pendiente") : tx("Mark as done", "Marcar como hecha"))
            .accessibilityLabel(task.isCompleted ? tx("Mark as not done", "Marcar como pendiente") : tx("Mark as done", "Marcar como hecha"))
            VStack(alignment: .leading, spacing: 2) {
                if editing == task.id {
                    TextField(tx("Task", "Tarea"), text: $title)
                        .textFieldStyle(.plain).font(.system(size: 12.5))
                        .focused($focused)
                        .onAppear { title = task.displayTitle; focused = true }
                        .onSubmit { service.rename(task, to: title, listID: listID); editing = nil }
                        .onExitCommand { editing = nil }
                } else {
                    Text(task.displayTitle.isEmpty ? tx("(No title)", "(Sin título)") : task.displayTitle)
                        .font(.system(size: 12.5))
                        .strikethrough(task.isCompleted)
                        .foregroundStyle(task.isCompleted ? FlyoutStyle.tertiary(dark: dark) : .primary)
                        .lineLimit(2)
                        .opacity(local ? 0.6 : 1)
                        .onTapGesture(count: 2) { if !task.isCompleted && !local { editing = task.id } }
                }
                if let label, !task.isCompleted || bucket != .none {
                    HStack(spacing: 3) {
                        Image(systemName: "calendar").font(.system(size: 9))
                        Text(label)
                    }
                    .font(.system(size: 10.5, weight: bucket == .overdue || bucket == .today ? .semibold : .regular))
                    .foregroundStyle(dueColor(bucket))
                }
                if let notes = task.trimmedNotes {
                    Text(notes).font(.system(size: 10.5)).foregroundStyle(FlyoutStyle.tertiary(dark: dark)).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if !local && (hover || editing == task.id) { actions }
        }
        .padding(.leading, CGFloat(depth) * 22)
        .padding(.vertical, 6).padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hover ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .accessibilityElement(children: .contain)
    }

    private func dueColor(_ bucket: TaskDueBucket) -> Color {
        switch bucket {
        case .overdue: StatusColor.color(.critical, dark: dark)
        case .today: accent
        default: FlyoutStyle.tertiary(dark: dark)
        }
    }

    private var actions: some View {
        let calendar = Calendar.current
        let today = TaskDay(date: Date(), calendar: calendar)
        return Menu {
            if !task.isCompleted {
                ForEach(TaskDueChoice.allCases, id: \.self) { choice in
                    Button(dueChoiceTitle(choice)) {
                        service.setDue(task, choice.day(today: today, calendar: calendar), listID: listID)
                    }
                }
                Divider()
                Button(tx("Rename", "Cambiar nombre")) { editing = task.id }
            }
            if let link = task.webViewLink, let url = URL(string: link) {
                Button(tx("Open in Google Tasks", "Abrir en Google Tasks")) {
                    NotificationCenter.default.post(name: .flyoutHide, object: nil)
                    NSWorkspace.shared.open(url)
                }
            }
            Divider()
            Button(tx("Delete", "Eliminar"), role: .destructive) { service.delete(task, listID: listID) }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).frame(width: 22, height: 20)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .tint(FlyoutStyle.secondary(dark: dark))
        .help(tx("Task actions", "Acciones de la tarea"))
        .accessibilityLabel(tx("Actions for \(task.displayTitle)", "Acciones de \(task.displayTitle)"))
    }
}

// MARK: - Settings → Integrations → Tasks

struct TasksSettingsPane: View {
    @ObservedObject var service: TasksService
    @State private var newList = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SectionTitle(text: tx("Account", "Cuenta"))
            Card { accountRow }
            if service.hasAccount && service.phase == .connected {
                SectionTitle(text: tx("Lists shown in Cala", "Listas que muestra Cala"))
                Card {
                    if service.lists.isEmpty {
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
                                .disabled(TasksLogic.cleanTitle(newList) == nil)
                        }
                    }
                }
                Text(tx("Only the lists you turn on appear in the tray. Each list is a topic and syncs with Google Tasks on Android, iPhone, Gmail and Google Calendar.",
                        "Solo las listas activadas aparecen en la bandeja. Cada lista es un tema y se sincroniza con Google Tasks en Android, iPhone, Gmail y Google Calendar."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { if service.phase == .connected { service.refresh(force: false) } }
    }

    private func create() {
        guard TasksLogic.cleanTitle(newList) != nil else { return }
        service.createList(newList)
        newList = ""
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
                       caption: service.phase == .needsSignIn
                           ? (service.connectError ?? tx("Google ended Cala’s access. Sign in again to keep syncing.",
                                                         "Google cerró el acceso de Cala. Vuelve a iniciar sesión para seguir sincronizando."))
                           : lastSyncCaption) {
                HStack(spacing: 8) {
                    if service.phase == .needsSignIn {
                        Button(tx("Sign In Again…", "Volver a iniciar sesión…")) { service.connect() }
                    }
                    Button(tx("Disconnect", "Desconectar"), role: .destructive) { service.disconnect() }
                }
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

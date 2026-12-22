import AppKit
import CryptoKit
import Network

/// Google Tasks for the tray: the account (refresh token in the Keychain through the Mail helper), which lists Cala
/// shows, the pending tasks of those lists, and optimistic edits. Pure parts live in TasksCore.swift.
@MainActor
final class TasksService: ObservableObject {
    static let shared = TasksService()
    private static let session = URLSession(configuration: TasksTransport.configuration())

    enum Phase: Equatable {
        /// This build carries no Google client (built without ~/.config/cala/google-oauth-client.json).
        case unavailable
        case disconnected
        case connecting
        case connected
        /// Google refused the saved sign-in (revoked, expired): the account stays listed until reconnected.
        case needsSignIn
    }

    @Published private(set) var phase: Phase = .disconnected
    @Published private(set) var email: String?
    @Published private(set) var lists: [GTaskList] = []
    @Published private(set) var shownListIDs: [String] = []
    @Published var selectedListID: String? { didSet { if oldValue != selectedListID { saveState() } } }
    /// Pending tasks by list id.
    @Published private(set) var pending: [String: [GTask]] = [:]
    /// Recently completed tasks by list id, loaded when the Completed section is opened.
    @Published private(set) var completed: [String: [GTask]] = [:]
    /// Lists whose last read ended before Google's last page.
    @Published private(set) var incompletePending: Set<String> = []
    @Published private(set) var incompleteCompleted: Set<String> = []
    @Published private(set) var loadingLists: Set<String> = []
    @Published private(set) var syncing = false
    @Published private(set) var lastSync: Date?
    /// A short message under the list after a failed action or sync. nil when everything went through.
    @Published var notice: String?
    /// The last background sync failed (offline, Google error). Cleared by the next good sync.
    @Published private(set) var syncProblem: TasksError?
    @Published private(set) var connectError: String?
    @Published private(set) var disconnecting = false
    /// An account left this Mac but its access could not be ended at Google. Settings shows it once.
    @Published private(set) var accessRemains = false

    @Published private(set) var composerDrafts: [TaskDraftLocation: [TaskComposerDraft]] = [:]
    private var editDrafts: [TaskDraftLocation: [TaskEditDraft]] = [:]
    /// The newest submission of each text field: an older one that fails later does not come back as a draft.
    private var textEdits: [TaskDraftLocation: (title: UInt64, notes: UInt64)] = [:]
    private var textEditSequence: UInt64 = 0

    private var running = false
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var accessToken: (value: String, expires: Date)?
    private var refreshToken: String?
    private var loopback: OAuthLoopback?
    private var connectTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshID: UUID?
    private var refreshingListsOnly = false
    /// An edit overlapped a read: the next panel open syncs again. `lastSync` still says when the last sync was.
    private var needsSync = false
    /// One token refresh at a time; concurrent callers await it.
    private var tokenTask: Task<String, Error>?
    /// The last revocation. A new sign-in waits for it: Google ends every access of the account it revokes.
    private var revocation: Task<Void, Never>?
    private var disconnection: Task<Void, Never>?
    private var generation = 0
    private var edits: [String: [String: UUID]] = [:]

    private var listVersion = 0
    private var listRevisions: [String: TaskListRevision] = [:]
    private var pendingReads: [String: (id: UUID, task: Task<Bool, Never>)] = [:]
    private var completedReads: [String: Task<Void, Never>] = [:]
    private var subtaskInserts: [String: [String: (id: String, task: Task<Void, Never>)]] = [:]
    private var insertSequence: UInt64 = 0

    static let backgroundInterval: TimeInterval = 10 * 60
    static let panelRefreshAfter: TimeInterval = 30

    private init() {
        loadState()
        Self.clearLegacyCache()
        if Self.client == nil { phase = .unavailable } else if email != nil { phase = .connected }
    }

    private static func clearLegacyCache() {
        let key = "tasksURLCacheMigrated"
        guard !UserDefaults.standard.bool(forKey: key), let bundleID = Bundle.main.bundleIdentifier,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let database = caches.appendingPathComponent(bundleID).appendingPathComponent("Cache.db")
        Task {
            let migrated = await Task.detached(priority: .utility) {
                TasksTransport.removeLegacyResponses(database: database, cache: .shared)
            }.value
            if migrated { UserDefaults.standard.set(true, forKey: key) }
        }
    }

    // MARK: Configuration

    static var client: GoogleClient? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "CalaGoogleClientID") as? String, !id.isEmpty,
              let secret = Bundle.main.object(forInfoDictionaryKey: "CalaGoogleClientSecret") as? String, !secret.isEmpty
        else { return nil }
        return GoogleClient(id: id, secret: secret)
    }

    /// The tray item shows once an account is connected (also while it needs a new sign-in, to say so).
    var hasAccount: Bool { email != nil }

    var shownLists: [GTaskList] { TasksLogic.shownLists(lists, shownIDs: shownListIDs) }

    var currentListID: String? {
        let shown = shownLists
        if let selectedListID, shown.contains(where: { $0.id == selectedListID }) { return selectedListID }
        return shown.first?.id
    }

    /// Tasks due today or earlier across the shown lists.
    var attentionCount: Int {
        let calendar = TaskDay.localCalendar()
        let today = TaskDay(date: Date(), calendar: calendar)
        return shownListIDs.reduce(0) { $0 + TasksLogic.attentionCount(pending[$1] ?? [], today: today) }
    }

    // MARK: Lifecycle (TrayModule)

    func start() {
        guard !running else { return }
        running = true
        if refreshingListsOnly { cancelReads() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.backgroundInterval, repeats: true) { _ in
            MainActor.assumeIsolated { TasksService.shared.refresh(force: true) }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { TasksService.shared.refresh(force: true) }
        }
        refresh(force: true)
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate(); timer = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        cancelReads()
        clearCompleted()
    }

    /// The panel opened: fresh data unless the last sync was moments ago.
    func panelOpened() {
        refresh(force: false)
    }

    func panelClosed() {
        clearCompleted()
        notice = nil
    }

    private func cancelReads() {
        refreshTask?.cancel(); refreshTask = nil; refreshID = nil; syncing = false; refreshingListsOnly = false
        for read in pendingReads.values { read.task.cancel() }
        pendingReads = [:]
        loadingLists = []
    }

    private func clearCompleted() {
        for read in completedReads.values { read.cancel() }
        completedReads = [:]
        completed = [:]
        incompleteCompleted = []
    }

    // MARK: Sign-in

    func connect() {
        guard let client = Self.client, phase != .connecting, !disconnecting else { return }
        let previous = phase
        phase = .connecting
        connectError = nil
        accessRemains = false
        let verifier = Self.randomURLSafe(64)
        let challenge = GoogleOAuth.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafe(24)
        let hint = email
        let server = OAuthLoopback(spanish: tx("en", "es") == "es")
        loopback?.cancel()
        loopback = server
        connectTask = Task {
            do {
                await revocation?.value
                let port = try await server.start(expectedState: state)
                try Task.checkCancellation()
                let redirect = "http://127.0.0.1:\(port)"
                NSWorkspace.shared.open(GoogleOAuth.authURL(client: client, redirect: redirect, challenge: challenge,
                                                            state: state, loginHint: hint))
                let code = try await server.waitForCode(timeout: 300)
                let tokens = try await Self.exchange(client: client, code: code, verifier: verifier, redirect: redirect)
                guard let newRefresh = tokens.refresh_token, let access = tokens.access_token else { throw TasksError.signInFailed }
                guard tokens.grantsTasks else { throw TasksError.missingScope }
                guard let address = tokens.id_token.flatMap(GoogleOAuth.email(fromIDToken:)) else { throw TasksError.signInFailed }
                try Task.checkCancellation()
                connectTask = nil
                try await Self.keychainSet(newRefresh, account: address)
                if let old = email, old.lowercased() != address.lowercased() {
                    do { revoke(try await Self.removeCredentials(account: old, token: refreshToken)) } catch {
                        log("tasks: could not remove the previous sign-in")
                    }
                    email = address
                    shownListIDs = []; selectedListID = nil; lists = []; pending = [:]; incompletePending = []
                    notice = nil; syncProblem = nil; lastSync = nil
                }
                generation += 1
                edits = [:]
                tokenTask?.cancel(); tokenTask = nil
                cancelReads()
                clearCompleted()
                listRevisions = [:]
                subtaskInserts = [:]
                refreshToken = newRefresh
                accessToken = (access, Date().addingTimeInterval((tokens.expires_in ?? 3600) - 60))
                email = address
                connectError = nil
                accessRemains = false
                phase = .connected
                saveState()
                log("tasks: signed in")
                NSApp.activate(ignoringOtherApps: true)
                refreshForSettings(force: true)
                SettingsWindowController.shared.show(detail: .tasks)
            } catch {
                let failure = Task.isCancelled ? TasksError.signInFailed : (error as? TasksError ?? .signInFailed)
                log("tasks: sign-in failed \(failure)")
                phase = email == nil ? .disconnected : previous
                connectError = failure.message
            }
            if loopback === server { loopback = nil; connectTask = nil }
            server.cancel()
        }
    }

    func cancelConnect() {
        connectTask?.cancel()
        loopback?.cancel()
    }

    func disconnect() {
        guard let account = email, phase != .connecting, !disconnecting else { return }
        let token = refreshToken
        disconnecting = true
        connectError = nil
        cancelReads()
        clearCompleted()
        tokenTask?.cancel()
        let refreshingToken = tokenTask
        disconnection = Task {
            _ = await refreshingToken?.result
            defer { disconnecting = false }
            do {
                revoke(try await Self.removeCredentials(account: account, token: token))
            } catch {
                accessToken = nil
                connectError = (error as? TasksError ?? .keychain).message
                return
            }
            generation += 1
            edits = [:]; listRevisions = [:]; subtaskInserts = [:]; tokenTask = nil
            email = nil; refreshToken = nil; accessToken = nil
            lists = []; shownListIDs = []; selectedListID = nil; pending = [:]; incompletePending = []
            notice = nil; syncProblem = nil; lastSync = nil
            phase = Self.client == nil ? .unavailable : .disconnected
            saveState()
        }
    }

    /// Uninstall: the same as Disconnect, waiting for it. Throws when the sign-in may still be saved.
    func disconnectForUninstall() async throws {
        cancelConnect()
        await connectTask?.value
        disconnect()
        await disconnection?.value
        guard email == nil, phase != .connecting else { throw TasksError.keychain }
    }

    func finishRevocation() async { await revocation?.value }

    private static func removeCredentials(account: String, token: String?) async throws -> String? {
        try await TasksTransport.removeCredentials(token: token, read: { try await keychainGet(account: account) },
                                                   delete: { try await keychainSet(nil, account: account) })
    }

    /// Runs after the account is gone from this Mac, so being offline never keeps it listed.
    private func revoke(_ token: String?) {
        if token == nil { log("tasks: no saved token to revoke") }
        revocation = Task {
            let ended = await TasksTransport.endAccess(token: token) { token in
                do { try await Self.sendRevocation(token) } catch {
                    log("tasks: revocation failed \(error as? TasksError ?? .offline)")
                    throw error
                }
            }
            accessRemains = !ended
        }
    }

    func accessNoticeSeen() { accessRemains = false }

    private static func sendRevocation(_ token: String) async throws {
        var request = URLRequest(url: GoogleOAuth.revokeEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = GoogleOAuth.revokeBody(token: token)
        request.timeoutInterval = 20
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw TasksError.offline }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard TasksTransport.revocationSucceeded(status: status, body: data) else { throw TasksError.server(status) }
    }

    // MARK: Lists

    func setShown(_ listID: String, _ shown: Bool) {
        if shown {
            guard !shownListIDs.contains(listID) else { return }
            shownListIDs.append(listID)
            if selectedListID == nil { selectedListID = listID }
            saveState()
            _ = pendingRead(listID)
        } else {
            shownListIDs.removeAll { $0 == listID }
            pendingReads.removeValue(forKey: listID)?.task.cancel()
            loadingLists.remove(listID)
            completedReads.removeValue(forKey: listID)?.cancel()
            pending[listID] = nil; completed[listID] = nil
            incompletePending.remove(listID); incompleteCompleted.remove(listID)
            if selectedListID == listID { selectedListID = shownListIDs.first }
            saveState()
        }
    }

    func moveShown(_ listID: String, by offset: Int) {
        guard let i = shownListIDs.firstIndex(of: listID) else { return }
        let j = i + offset
        guard shownListIDs.indices.contains(j) else { return }
        shownListIDs.swapAt(i, j)
        saveState()
    }

    func createList(_ title: String) async -> Bool {
        guard phase == .connected, !disconnecting, let title = TasksLogic.cleanTitle(title) else { return false }
        let gen = generation
        do {
            let list: GTaskList = try await call(TasksAPI.createList(title: title))
            guard gen == generation else { return false }
            listVersion += 1
            lists.removeAll { $0.id == list.id }
            lists.append(list)
            setShown(list.id, true)
            selectedListID = list.id
            notice = nil
            return true
        } catch {
            guard gen == generation else { return false }
            report(error, tx("Couldn’t create the list “\(title)”.", "No se pudo crear la lista «\(title)»."))
            return false
        }
    }

    // MARK: Sync

    func refreshForSettings(force: Bool = false) {
        refresh(force: force, listsOnly: !running)
    }

    func refresh(force: Bool, listsOnly: Bool = false) {
        guard (running || listsOnly), email != nil, phase == .connected, !disconnecting else { return }
        if !listsOnly, !force, !needsSync, let lastSync, Date().timeIntervalSince(lastSync) < Self.panelRefreshAfter { return }
        guard refreshTask == nil else { return }
        let gen = generation
        let id = UUID()
        refreshID = id
        refreshingListsOnly = listsOnly
        syncing = true
        refreshTask = Task {
            // Only this run clears the handle: a run cancelled by stop() must not clear the next one's.
            var reload = false
            defer {
                if refreshID == id {
                    refreshID = nil; refreshTask = nil; syncing = false; refreshingListsOnly = false
                    if reload { refresh(force: true, listsOnly: listsOnly) }
                }
            }
            do {
                let version = listVersion
                var all: [GTaskList] = []
                var token: String?
                repeat {
                    try Task.checkCancellation()
                    let page: GPage<GTaskList> = try await call(TasksAPI.lists(pageToken: token))
                    all += page.items ?? []
                    token = page.nextPageToken
                } while token != nil && all.count < 1000
                guard gen == generation, !Task.isCancelled else { return }
                guard version == listVersion else { reload = true; return }
                lists = all
                let known = Set(all.map(\.id))
                if shownListIDs.contains(where: { !known.contains($0) }) {
                    shownListIDs = shownListIDs.filter(known.contains)
                    saveState()
                }
                for listID in pending.keys where !known.contains(listID) { pending[listID] = nil }
                if listsOnly { syncProblem = nil; return }
                let jobs = shownListIDs.map { pendingRead($0) }
                var loaded = true
                for job in jobs {
                    if await job?.value != true { loaded = false }
                }
                guard gen == generation, !Task.isCancelled else { return }
                // A list that failed to load keeps the warning and is retried on the next panel open.
                if loaded { lastSync = Date(); needsSync = false; syncProblem = nil }
            } catch {
                guard gen == generation, !Task.isCancelled else { return }
                report(error, nil)
            }
        }
    }

    @discardableResult
    private func pendingRead(_ listID: String) -> Task<Bool, Never>? {
        guard running, phase == .connected, !disconnecting, shownListIDs.contains(listID) else { return nil }
        let revision = listRevisions[listID] ?? TaskListRevision()
        if revision.writes > 0 {
            listRevisions[listID]?.reloadNeeded = true
            needsSync = true
            return nil
        }
        if let read = pendingReads[listID] { return read.task }
        let id = UUID()
        loadingLists.insert(listID)
        let task = Task {
            defer {
                if pendingReads[listID]?.id == id {
                    pendingReads[listID] = nil
                    loadingLists.remove(listID)
                    reloadPendingIfNeeded(listID)
                }
            }
            do {
                let read = try await allTasks(list: listID, completedSince: nil)
                guard !Task.isCancelled, pendingReads[listID]?.id == id else { return false }
                guard (listRevisions[listID] ?? TaskListRevision()).canApply(revision.version) else { return false }
                pending[listID] = TasksLogic.mergeRead(read.rows, with: pending[listID] ?? [], complete: read.complete)
                if read.complete { incompletePending.remove(listID) }
                else { incompletePending.insert(listID); lastSync = nil }
                return read.complete
            } catch {
                guard !Task.isCancelled, pendingReads[listID]?.id == id else { return false }
                if (listRevisions[listID] ?? TaskListRevision()).canApply(revision.version) { report(error, nil) }
                return false
            }
        }
        pendingReads[listID] = (id, task)
        return task
    }

    private func beginWrite(_ listID: String, reload: Bool = false) {
        listRevisions[listID, default: TaskListRevision()].beginWrite()
        if reload || pendingReads[listID] != nil {
            listRevisions[listID]?.reloadNeeded = true
            needsSync = true
        }
    }

    private func endWrite(_ listID: String, generation gen: Int) {
        guard gen == generation else { return }
        listRevisions[listID]?.endWrite()
        reloadPendingIfNeeded(listID)
    }

    private func reloadPendingIfNeeded(_ listID: String) {
        guard pendingReads[listID] == nil, let revision = listRevisions[listID],
              revision.writes == 0, revision.reloadNeeded else { return }
        listRevisions[listID]?.reloadNeeded = false
        pendingRead(listID)
    }

    func loadCompleted(_ listID: String) {
        guard running, phase == .connected, !disconnecting, completedReads[listID] == nil else { return }
        let gen = generation
        completedReads[listID] = Task {
            defer { if !Task.isCancelled, gen == generation { completedReads[listID] = nil } }
            do {
                let since = Calendar.current.date(byAdding: .day, value: -14, to: Date()) ?? Date()
                let read = try await allTasks(list: listID, completedSince: since)
                guard !Task.isCancelled, gen == generation else { return }
                let rows = TasksLogic.mergeRead(read.rows, with: completed[listID] ?? [], complete: read.complete)
                completed[listID] = TasksLogic.recentlyCompleted(rows)
                if read.complete { incompleteCompleted.remove(listID) } else { incompleteCompleted.insert(listID) }
            } catch {
                guard !Task.isCancelled, gen == generation else { return }
                completed[listID] = [] // Ends the spinner; the notice says what happened.
                report(error, tx("Couldn’t load completed tasks.", "No se pudieron cargar las completadas."))
            }
        }
    }

    private func allTasks(list: String, completedSince: Date?) async throws -> (rows: [GTask], complete: Bool) {
        var out: [GTask] = []
        var token: String?
        var seen: Set<String> = []
        var pages = 0
        repeat {
            try Task.checkCancellation()
            let page: GPage<GTask> = try await call(TasksAPI.tasks(list: list, completedSince: completedSince, pageToken: token))
            out += page.items ?? []
            pages += 1
            token = page.nextPageToken
            // Google pages before filtering, so even empty pages may have a continuation.
            if let token, !seen.insert(token).inserted { break }
        } while token != nil && out.count < 2000 && pages < 20
        if pages > 1 || token != nil { log("tasks: list read in \(pages) pages, \(out.count) tasks, complete=\(token == nil)") }
        return (out, token == nil)
    }

    // MARK: Edits (optimistic; a failure puts the list back and says so)

    func keepComposerDraft(_ draft: TaskComposerDraft, at location: TaskDraftLocation, first: Bool = false) {
        guard !draft.isEmpty else { return }
        var draft = draft
        draft.recovered = true
        if first { composerDrafts[location, default: []].insert(draft, at: 0) }
        else { composerDrafts[location, default: []].append(draft) }
    }

    func takeComposerDraft(at location: TaskDraftLocation, ifEmpty draft: TaskComposerDraft) -> TaskComposerDraft? {
        guard draft.isEmpty, composerDrafts[location]?.isEmpty == false else { return nil }
        let next = composerDrafts[location]?.removeFirst()
        if composerDrafts[location]?.isEmpty == true { composerDrafts[location] = nil }
        return next
    }

    func keepEditDraft(_ draft: TaskEditDraft, at location: TaskDraftLocation, first: Bool = false) {
        guard !TasksLogic.changedFields(base: draft.base, draft: draft.text).isEmpty else { return }
        if first { editDrafts[location, default: []].insert(draft, at: 0) }
        else { editDrafts[location, default: []].append(draft) }
    }

    func takeEditDraft(at location: TaskDraftLocation) -> TaskEditDraft? {
        guard editDrafts[location]?.isEmpty == false else { return nil }
        let next = editDrafts[location]?.removeFirst()
        if editDrafts[location]?.isEmpty == true { editDrafts[location] = nil }
        return next
    }

    func add(_ draft: TaskComposerDraft, at location: TaskDraftLocation) -> Bool {
        guard let title = TasksLogic.cleanTitle(draft.title), phase == .connected, !disconnecting,
              email?.lowercased() == location.account else { return false }
        let listID = location.listID, parent = location.itemID, due = draft.day
        let notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let queued = parent.flatMap { subtaskInserts[listID]?[$0]?.task }
        insertSequence += 1
        var temp = GTask(id: "local-" + UUID().uuidString, title: title, status: "needsAction", due: due?.rfc3339,
                         position: parent == nil ? "" : TasksLogic.temporarySubtaskPosition(insertSequence))
        temp.notes = notes.isEmpty ? nil : notes
        temp.parent = parent
        pending[listID, default: []].insert(temp, at: 0)
        let gen = generation
        beginWrite(listID)
        let insert = Task {
            defer {
                if let parent, subtaskInserts[listID]?[parent]?.id == temp.id { subtaskInserts[listID]?[parent] = nil }
                endWrite(listID, generation: gen)
            }
            await queued?.value
            guard gen == generation else { keepComposerDraft(draft, at: location); return }
            // Choose the last acknowledged subtask after the preceding insert has finished.
            let previous = parent.flatMap { id in
                TasksLogic.ordered(pending[listID] ?? []).last {
                    $0.task.parent == id && !$0.task.id.hasPrefix("local-")
                }?.task.id
            }
            do {
                let created: GTask = try await call(TasksAPI.insert(list: listID, title: title, due: due, notes: temp.notes, parent: parent,
                                                                       previous: previous))
                guard gen == generation, shownListIDs.contains(listID) else { return }
                pending[listID] = TasksLogic.acknowledgeInsert(created, temporaryID: temp.id, in: pending[listID] ?? [])
            } catch {
                keepComposerDraft(draft, at: location)
                guard gen == generation else { return }
                pending[listID]?.removeAll { $0.id == temp.id }
                // Google may have added it before the answer was lost: reading the list shows it next to the draft.
                listRevisions[listID]?.reloadNeeded = true
                needsSync = true
                report(error, tx("Couldn’t add “\(title)”.", "No se pudo añadir «\(title)»."))
            }
        }
        if let parent { subtaskInserts[listID, default: [:]][parent] = (temp.id, insert) }
        return true
    }

    func toggle(_ task: GTask, listID: String) {
        guard !task.id.hasPrefix("local-") else { return }
        let next = TasksLogic.toggled(task, now: Date())
        if next.isCompleted {
            // Completing a task completes its pending subtasks too, as Google's own apps do.
            let children = (pending[listID] ?? []).filter { $0.parent == task.id && !$0.id.hasPrefix("local-") }
            for child in children { toggle(child, listID: listID) }
            pending[listID]?.removeAll { $0.id == task.id }
            if completed[listID] != nil { completed[listID]?.insert(next, at: 0) }
        } else {
            completed[listID]?.removeAll { $0.id == task.id }
            pending[listID, default: []].append(next)
        }
        let gen = generation
        beginWrite(listID)
        Task {
            defer { endWrite(listID, generation: gen) }
            do {
                let saved: GTask = try await call(TasksAPI.setCompleted(list: listID, task: task.id, next.isCompleted))
                guard gen == generation else { return }
                replace(saved.id, in: listID, with: saved)
            } catch {
                guard gen == generation else { return }
                // Put it back where it was, once (a refresh may already have brought it back).
                pending[listID]?.removeAll { $0.id == task.id }
                completed[listID]?.removeAll { $0.id == task.id }
                if next.isCompleted { pending[listID, default: []].append(task) }
                else if completed[listID] != nil { completed[listID]?.insert(task, at: 0) }
                report(error, tx("Couldn’t update “\(task.displayTitle)”.", "No se pudo actualizar «\(task.displayTitle)»."))
            }
        }
    }

    func setDue(_ task: GTask, _ due: TaskDay?, listID: String) {
        var draft = task
        draft.due = due?.rfc3339
        edit(task, draft: draft, listID: listID, request: TasksAPI.setDue(list: listID, task: task.id, due)) {
            $0.due = $1.due
        }
    }

    func editText(_ task: GTask, draft text: TaskEditDraft, at location: TaskDraftLocation) {
        let changes = TasksLogic.changedFields(base: text.base, draft: text.text)
        guard !changes.isEmpty else { return }
        guard phase == .connected, !disconnecting, email?.lowercased() == location.account else {
            keepEditDraft(text, at: location, first: true)
            return
        }
        let listID = location.listID
        textEditSequence += 1
        let submission = textEditSequence
        if changes.title != nil { textEdits[location, default: (0, 0)].title = submission }
        if changes.notes != nil { textEdits[location, default: (0, 0)].notes = submission }
        let superseded = editDrafts.removeValue(forKey: location) ?? []
        for old in superseded { keepEditDraft(old.dropping(title: changes.title != nil, notes: changes.notes != nil), at: location) }
        var draft = task
        if let title = changes.title { draft.title = title }
        if let notes = changes.notes { draft.notes = notes.isEmpty ? nil : notes }
        edit(task, draft: draft, listID: listID, request: TasksAPI.editText(list: listID, task: task.id, changes: changes),
             onFailure: {
                 let newest = self.textEdits[location] ?? (0, 0)
                 self.keepEditDraft(text.dropping(title: newest.title > submission, notes: newest.notes > submission), at: location)
             }) {
            if changes.title != nil { $0.title = $1.title }
            if changes.notes != nil { $0.notes = $1.notes }
        }
    }

    /// Drag and drop: moves `task` onto `target`'s place among `siblings` (the ids in their shown order,
    /// all sharing `parent`). The new order shows at once; then the list reloads with Google's positions.
    func move(_ task: GTask, onto target: String, siblings: [String], parent: String?, listID: String) {
        guard !task.id.hasPrefix("local-"), let result = TasksLogic.moved(siblings, task.id, onto: target) else { return }
        for (index, id) in result.order.enumerated() {
            if let i = pending[listID]?.firstIndex(where: { $0.id == id }) {
                pending[listID]?[i].position = String(format: "%020d", index)
            }
        }
        let gen = generation
        beginWrite(listID, reload: true)
        Task {
            defer { endWrite(listID, generation: gen) }
            do {
                let _: GTask = try await call(TasksAPI.move(list: listID, task: task.id, parent: parent, previous: result.previous))
            } catch {
                guard gen == generation else { return }
                report(error, tx("Couldn’t move “\(task.displayTitle)”.", "No se pudo mover «\(task.displayTitle)»."))
            }
        }
    }

    func delete(_ task: GTask, listID: String) {
        guard !task.id.hasPrefix("local-") else { return }
        // Its subtasks go with it, as in Google Tasks.
        let removed = (pending[listID] ?? []).filter {
            ($0.id == task.id || $0.parent == task.id) && !$0.id.hasPrefix("local-")
        }
        let removedDone = (completed[listID] ?? []).filter { $0.id == task.id }
        pending[listID]?.removeAll { $0.id == task.id || $0.parent == task.id }
        completed[listID]?.removeAll { $0.id == task.id }
        let gen = generation
        beginWrite(listID, reload: (listRevisions[listID]?.writes ?? 0) > 0)
        Task {
            defer { endWrite(listID, generation: gen) }
            do {
                try await callEmpty(TasksAPI.delete(list: listID, task: task.id))
            } catch TasksError.notFound {
                // Already gone elsewhere.
            } catch {
                guard gen == generation else { return }
                // Only what this delete took out comes back; anything changed meanwhile stays.
                let present = Set((pending[listID] ?? []).map(\.id))
                pending[listID, default: []].append(contentsOf: removed.filter { !present.contains($0.id) })
                if !removedDone.isEmpty, completed[listID] != nil {
                    let presentDone = Set((completed[listID] ?? []).map(\.id))
                    completed[listID]?.insert(contentsOf: removedDone.filter { !presentDone.contains($0.id) }, at: 0)
                }
                report(error, tx("Couldn’t delete “\(task.displayTitle)”.", "No se pudo eliminar «\(task.displayTitle)»."))
            }
        }
    }

    private func edit(_ task: GTask, draft: GTask, listID: String, request: URLRequest,
                      onFailure: (() -> Void)? = nil, apply: @escaping (inout GTask, GTask) -> Void) {
        guard !task.id.hasPrefix("local-") else { return }
        func current() -> GTask? {
            pending[listID]?.first(where: { $0.id == task.id }) ?? completed[listID]?.first(where: { $0.id == task.id })
        }
        let previous = current() ?? task
        var next = previous
        apply(&next, draft)
        replace(task.id, in: listID, with: next)
        let gen = generation
        let id = UUID()
        beginWrite(listID, reload: edits[listID]?[task.id] != nil)
        edits[listID, default: [:]][task.id] = id
        Task {
            defer { endWrite(listID, generation: gen) }
            defer { if edits[listID]?[task.id] == id { edits[listID]?[task.id] = nil } }
            do {
                let saved: GTask = try await call(request)
                guard gen == generation, edits[listID]?[task.id] == id, var row = current() else { return }
                apply(&row, saved)
                replace(task.id, in: listID, with: row)
            } catch {
                onFailure?()
                guard gen == generation else { return }
                if edits[listID]?[task.id] == id, var row = current() {
                    apply(&row, previous)
                    replace(task.id, in: listID, with: row)
                }
                report(error, tx("Couldn’t update “\(task.displayTitle)”.", "No se pudo actualizar «\(task.displayTitle)»."))
            }
        }
    }

    @discardableResult
    private func replace(_ id: String, in listID: String, with task: GTask) -> Bool {
        var found = false
        if let i = pending[listID]?.firstIndex(where: { $0.id == id }) { pending[listID]?[i] = task; found = true }
        if let i = completed[listID]?.firstIndex(where: { $0.id == id }) { completed[listID]?[i] = task; found = true }
        return found
    }

    private func report(_ error: Error, _ message: String?) {
        log("tasks: \(error as? TasksError ?? .offline)")
        guard email != nil else { return } // Disconnected meanwhile: nothing to say.
        if case TasksError.needsSignIn = error {
            phase = .needsSignIn
            notice = nil
            return
        }
        if case TasksError.missingScope = error {
            phase = .needsSignIn
            connectError = TasksError.missingScope.message
            notice = nil
            return
        }
        let known = error as? TasksError ?? .offline
        if let message { notice = message + " " + known.hint } else { syncProblem = known }
    }

    // MARK: HTTP

    private func call<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await authorized(request)
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            log("tasks: decode \(T.self) failed")
            throw TasksError.badResponse
        }
    }

    private func callEmpty(_ request: URLRequest) async throws {
        _ = try await authorized(request)
    }

    private func authorized(_ request: URLRequest, retried: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        guard !disconnecting else { throw CancellationError() }
        let gen = generation
        let token = try await validAccessToken(forceRefresh: retried)
        try Task.checkCancellation()
        guard gen == generation, !disconnecting else { throw CancellationError() }
        var request = request
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        let data: Data, response: URLResponse
        let started = Date()
        let route = ReportLog.Route(request: request)
        let method = ReportLog.Method(rawValue: request.httpMethod ?? "GET")
        func record(status: Int? = nil, bytes: Int? = nil, errorCode: Int? = nil) {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if let route, let method {
                ReportLog.record(.tasks(method: method, route: route, status: status, durationMS: ms, bytes: bytes, errorCode: errorCode))
            }
            let result = errorCode.map { "failed code=\($0)" } ?? "status=\(status ?? 0) bytes=\(bytes ?? 0)"
            log("tasks: \(method?.rawValue ?? "unknown") \(route?.rawValue ?? "unknown") \(result) \(ms) ms")
        }
        do { (data, response) = try await Self.session.data(for: request) } catch {
            record(errorCode: (error as NSError).code)
            throw TasksError.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        record(status: status, bytes: data.count)
        let outcome = TasksHTTPOutcome.of(status: status, body: data)
        // A write Google accepted is never a failure, even after Disconnect: its draft must not come back.
        if outcome == .ok { return data }
        try Task.checkCancellation()
        guard gen == generation else { throw CancellationError() }
        switch outcome {
        case .ok: return data
        case .unauthorized:
            if retried { throw TasksError.needsSignIn }
            accessToken = nil
            return try await authorized(request, retried: true)
        case .notFound: throw TasksError.notFound
        case .rateLimited: throw TasksError.rateLimited
        case .missingScope: throw TasksError.missingScope
        case .failed(let code):
            throw TasksError.server(code)
        }
    }

    private func validAccessToken(forceRefresh: Bool) async throws -> String {
        if !forceRefresh, let accessToken, accessToken.expires > Date() { return accessToken.value }
        if let tokenTask { return try await tokenTask.value }
        guard let client = Self.client, let account = email else { throw TasksError.needsSignIn }
        let gen = generation
        let task = Task { () throws -> String in
            if refreshToken == nil {
                let saved = try await Self.keychainGet(account: account)
                try Task.checkCancellation()
                guard gen == generation else { throw TasksError.needsSignIn }
                refreshToken = saved
            }
            guard let refresh = refreshToken else { throw TasksError.needsSignIn }
            var request = URLRequest(url: GoogleOAuth.tokenEndpoint)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = GoogleOAuth.refreshBody(client: client, refreshToken: refresh)
            request.timeoutInterval = 20
            let data: Data, response: URLResponse
            do { (data, response) = try await Self.session.data(for: request) } catch { throw TasksError.offline }
            // Disconnected or another account meanwhile: keep nothing from this one.
            try Task.checkCancellation()
            guard gen == generation else { throw TasksError.needsSignIn }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let tokens = try? JSONDecoder().decode(GoogleTokenResponse.self, from: data)
            if GoogleTokenFailure.needsSignIn(status: status, error: tokens?.error) {
                refreshToken = nil
                throw TasksError.needsSignIn
            }
            guard status == 200, let access = tokens?.access_token else { throw TasksError.server(status) }
            accessToken = (access, Date().addingTimeInterval((tokens?.expires_in ?? 3600) - 60))
            return access
        }
        tokenTask = task
        defer { if gen == generation { tokenTask = nil } }
        return try await task.value
    }

    private static func exchange(client: GoogleClient, code: String, verifier: String, redirect: String) async throws
        -> GoogleTokenResponse {
        var request = URLRequest(url: GoogleOAuth.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = GoogleOAuth.codeExchangeBody(client: client, code: code, verifier: verifier, redirect: redirect)
        request.timeoutInterval = 30
        let data: Data
        do { (data, _) = try await Self.session.data(for: request) } catch { throw TasksError.offline }
        guard let tokens = try? JSONDecoder().decode(GoogleTokenResponse.self, from: data) else { throw TasksError.signInFailed }
        if tokens.error != nil { throw TasksError.signInFailed }
        return tokens
    }

    // MARK: Keychain (the Mail helper, so updates do not ask for the Mac password again)

    private nonisolated static func keychainID(_ account: String) -> String { "google-tasks:" + account.lowercased() }

    private nonisolated static func keychainGet(account: String) async throws -> String? {
        let id = keychainID(account)
        return try await Task.detached(priority: .userInitiated) {
            do { return try MailKeychain.password(for: id) } catch { throw TasksError.keychain }
        }.value
    }

    private nonisolated static func keychainSet(_ token: String?, account: String) async throws {
        let id = keychainID(account)
        try await Task.detached(priority: .userInitiated) {
            do { try MailKeychain.set(token, for: id) } catch { throw TasksError.keychain }
        }.value
    }

    private static func randomURLSafe(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return GoogleOAuth.base64URL(data)
    }

    // MARK: State file (account and chosen lists; the token lives in the Keychain)

    private struct SavedState: Codable {
        var email: String?
        var shownListIDs: [String]
        var selectedListID: String?
    }

    private static var stateURL: URL { AppPaths.supportDirectory.appendingPathComponent("tasks-google.json") }

    private func loadState() {
        guard let data = try? Data(contentsOf: Self.stateURL),
              let saved = try? JSONDecoder().decode(SavedState.self, from: data) else { return }
        email = saved.email
        shownListIDs = saved.shownListIDs
        selectedListID = saved.selectedListID
    }

    private func saveState() {
        let saved = SavedState(email: email, shownListIDs: shownListIDs, selectedListID: selectedListID)
        do {
            try FileManager.default.createDirectory(at: AppPaths.supportDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: Self.stateURL, options: .atomic)
        } catch {
            log("tasks: could not save state code=\((error as NSError).code)")
        }
    }
}

enum TasksError: Error, Equatable {
    case offline, needsSignIn, notFound, rateLimited, badResponse, keychain, signInFailed, signInTimedOut, signInDenied
    case missingScope
    case server(Int)

    var message: String {
        switch self {
        case .offline: tx("Couldn’t reach Google Tasks. Check your connection.", "No se pudo conectar con Google Tasks. Revisa tu conexión.")
        case .needsSignIn: tx("Sign in to Google again.", "Vuelve a iniciar sesión en Google.")
        case .notFound: tx("That item no longer exists in Google Tasks.", "Eso ya no existe en Google Tasks.")
        case .rateLimited: tx("Google Tasks is busy. Try again in a minute.", "Google Tasks está ocupado. Prueba en un minuto.")
        case .badResponse, .server: tx("Google Tasks answered with an error. Try again.", "Google Tasks respondió con un error. Prueba otra vez.")
        case .keychain: tx("Cala couldn’t use the Keychain.", "Cala no pudo usar el Llavero.")
        case .signInFailed: tx("Sign-in didn’t finish. Try again.", "El inicio de sesión no terminó. Prueba otra vez.")
        case .signInTimedOut: tx("Sign-in timed out. Try again.", "Se agotó el tiempo para iniciar sesión. Prueba otra vez.")
        case .missingScope: tx("Google didn’t give Cala access to your tasks. Sign in again and tick the Google Tasks box.",
                               "Google no dio acceso a tus tareas. Vuelve a iniciar sesión y marca la casilla de Google Tasks.")
        case .signInDenied: tx("Google didn’t give Cala access. If this account isn’t a Cala tester yet, it can’t sign in.",
                               "Google no dio acceso a Cala. Si esta cuenta aún no es tester de Cala, no puede iniciar sesión.")
        }
    }

    /// The tail of an action notice.
    var hint: String {
        switch self {
        case .offline: tx("Check your connection.", "Revisa tu conexión.")
        case .rateLimited: tx("Try again in a minute.", "Prueba en un minuto.")
        case .notFound: tx("It was changed elsewhere.", "Se cambió en otro lugar.")
        default: tx("Try again.", "Prueba otra vez.")
        }
    }
}

/// The one-shot local web server Google redirects the browser to after sign-in (RFC 8252 loopback redirect).
final class OAuthLoopback: @unchecked Sendable {
    private let spanish: Bool
    private let queue = DispatchQueue(label: "local.cala.tasks.oauth")
    private var listener: NWListener?
    private var expectedState = ""
    private var continuation: CheckedContinuation<String, Error>?
    private var pendingResult: Result<String, Error>?
    private var finished = false

    init(spanish: Bool) { self.spanish = spanish }

    func start(expectedState: String) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        // Everything the listener's handlers read is set on `queue`; a Cancel that came first wins.
        let cancelled = queue.sync { () -> Bool in
            self.expectedState = expectedState
            if finished { return true }
            self.listener = listener
            return false
        }
        if cancelled { throw TasksError.signInFailed }
        return try await withCheckedThrowingContinuation { (ready: CheckedContinuation<UInt16, Error>) in
            // The handler runs on `queue` only, so this flag needs no lock.
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !once.done, let port = listener.port?.rawValue { once.done = true; ready.resume(returning: port) }
                case .failed(let error):
                    if !once.done { once.done = true; ready.resume(throwing: error) }
                    self.finish(.failure(TasksError.signInFailed))
                case .cancelled:
                    if !once.done { once.done = true; ready.resume(throwing: TasksError.signInFailed) }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
    }

    func waitForCode(timeout: TimeInterval) async throws -> String {
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(.failure(TasksError.signInTimedOut)) }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let result = self.pendingResult { continuation.resume(with: result) }
                else { self.continuation = continuation }
            }
        }
    }

    func cancel() {
        queue.async { self.finish(.failure(TasksError.signInFailed)) }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let head = String(decoding: data ?? Data(), as: UTF8.self)
            let outcome = OAuthRedirect.parse(requestHead: head, expectedState: self.expectedState)
            let english = !self.spanish
            let page: (title: String, text: String)
            switch outcome {
            case .code:
                page = english ? ("Cala is connected", "You can close this tab and go back to Cala.")
                               : ("Cala está conectada", "Puedes cerrar esta pestaña y volver a Cala.")
            case .denied:
                page = english ? ("Access not granted", "Cala didn’t get access to Google Tasks. You can close this tab.")
                               : ("Acceso no concedido", "Cala no obtuvo acceso a Google Tasks. Puedes cerrar esta pestaña.")
            case .ignore:
                page = ("Cala", "")
            }
            let status = outcome == .ignore ? "404 Not Found" : "200 OK"
            let html = "<!doctype html><meta charset=utf-8><title>\(page.title)</title><body style=\"font:16px -apple-system,sans-serif;"
                + "display:grid;place-items:center;height:90vh;color:#333\"><div style=\"text-align:center\"><h2>\(page.title)</h2>"
                + "<p>\(page.text)</p></div></body>"
            let body = Data(html.utf8)
            let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
                + "Connection: close\r\nCache-Control: no-store\r\n\r\n"
            connection.send(content: Data(response.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            switch outcome {
            case .code(let code): self.finish(.success(code))
            case .denied: self.finish(.failure(TasksError.signInDenied))
            case .ignore: break
            }
        }
    }

    /// On `queue`.
    private func finish(_ result: Result<String, Error>) {
        guard !finished else { return }
        finished = true
        listener?.cancel()
        listener = nil
        if let continuation { self.continuation = nil; continuation.resume(with: result) }
        else { pendingResult = result }
    }
}

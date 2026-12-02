import AppKit
import ApplicationServices

/// A single background attempt. The caller owns console verification and the login-window fallback.
final class FastUserSwitchAX {
    private static let userExtraID = "com.apple.menuextra.user"
    private static let controlCenterID = "com.apple.menuextra.controlcenter"
    private static let moduleID = "controlcenter-user"
    private static let controlCenterBundleID = "com.apple.controlcenter"
    private static let menuBarAgentBundleID = "com.apple.MenuBarAgent"

    struct Failure: Error, CustomStringConvertible {
        let step: String
        let reason: String
        var description: String { "\(step): \(reason)" }
    }

    struct Labels {
        var role = ""
        var subrole = ""
        var identifier = ""
        var title = ""
        var description = ""
        var attributedDescription = ""
        var enabled = true

        var accountLabels: [String] { [title, description, attributedDescription] }
    }

    struct Visit<Node> {
        let node: Node
        let parent: Node?
        let labels: Labels
        let depth: Int
    }

    struct Tree<Node> {
        var visits: [Visit<Node>] = []
        var complete = true
    }

    enum Match<Node> {
        case missing, ambiguous, unique(Node)
    }

    enum AccountPress: Equatable {
        case rejected(AXError)
        case sent(ContinuousClock.Instant)

        init(started: ContinuousClock.Instant, result: AXError) {
            switch result {
            case .actionUnsupported, .invalidUIElement, .illegalArgument, .notImplemented, .apiDisabled:
                self = .rejected(result)
            default:
                // Success and IPC timeouts can both mean the remote action went through.
                self = .sent(started)
            }
        }
    }

    enum ConsoleExit { case switched, stillWaiting, cancelled, delayed }
    static let pollInterval = 0.25

    static func pollForConsoleExit(
        since start: ContinuousClock.Instant,
        now: () -> ContinuousClock.Instant = { .now },
        wait: () -> Void = { Thread.sleep(forTimeInterval: pollInterval) },
        isCancelled: () -> Bool, onConsole: () -> Bool?
    ) -> ConsoleExit {
        repeat {
            wait()
            if isCancelled() { return .cancelled }
            if onConsole() == false { return .switched }
            // A delayed wake may have missed the entire switch.
            if start.duration(to: now()) > .seconds(6) { return .delayed }
        } while start.duration(to: now()) < .seconds(3)
        return .stillWaiting
    }

    /// AX elements can appear through several roots. Count each only once and bound the queue as well as the reads.
    static func walk<Node: Hashable>(
        _ roots: [Node], maxDepth: Int = 8, maxNodes: Int = 400,
        read: (Node) throws -> (Labels, [Node])
    ) rethrows -> Tree<Node> {
        var tree = Tree<Node>()
        var seen = Set<Node>()
        var queue: [(Node, Node?, Int)] = []
        func enqueue(_ nodes: [Node], parent: Node?, depth: Int) {
            for node in nodes where !seen.contains(node) {
                guard queue.count < maxNodes else { tree.complete = false; break }
                seen.insert(node)
                queue.append((node, parent, depth))
            }
        }
        enqueue(roots, parent: nil, depth: 0)
        var index = 0
        while index < queue.count {
            let (node, parent, depth) = queue[index]
            index += 1
            let (labels, children) = try read(node)
            tree.visits.append(Visit(node: node, parent: parent, labels: labels, depth: depth))
            if depth < maxDepth { enqueue(children, parent: node, depth: depth + 1) }
        }
        return tree
    }

    static func normalized(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    static func accountMatch<Node>(
        _ tree: Tree<Node>, names: [String], excludedLabels: Set<String>,
        excluded: (Node) -> Bool, supportsPress: (Node) throws -> Bool
    ) rethrows -> Match<Node> {
        guard tree.complete else { return .missing }
        let names = Set(names.map(normalized).filter { !$0.isEmpty })
        var matches = [Node]()
        for visit in tree.visits where !excluded(visit.node) {
            let labels = visit.labels
            let texts = Set(labels.accountLabels.map(normalized))
            guard labels.enabled, labels.identifier != moduleID,
                  texts.isDisjoint(with: excludedLabels), !texts.isDisjoint(with: names) else { continue }
            if try labels.role == kAXButtonRole || supportsPress(visit.node) {
                matches.append(visit.node)
                if matches.count > 1 { return .ambiguous }
            }
        }
        return matches.first.map(Match.unique) ?? .missing
    }

    static func accountListMatch<Node: Hashable>(
        _ tree: Tree<Node>, names: [String], markers: Set<String> = accountExclusions,
        supportsPress: (Node) throws -> Bool
    ) rethrows -> Match<Node> {
        guard tree.complete else { return .missing }
        let parents = Dictionary(uniqueKeysWithValues: tree.visits.map { ($0.node, $0) })
        func container(of visit: Visit<Node>) -> Node? {
            guard let parent = visit.parent, let entry = parents[parent] else { return nil }
            // Some lists wrap each button in its own row or cell.
            if entry.labels.role == kAXRowRole || entry.labels.role == kAXCellRole { return entry.parent }
            return parent
        }
        var lists = Set<Node>()
        for visit in tree.visits {
            let labels = visit.labels
            guard let list = container(of: visit),
                  !markers.isDisjoint(with: labels.accountLabels.map(normalized)),
                  try labels.role == kAXButtonRole || labels.role == kAXMenuItemRole || supportsPress(visit.node)
            else { continue }
            lists.insert(list)
        }
        var rows = tree
        rows.visits = tree.visits.filter { container(of: $0).map(lists.contains) ?? false }
        return try accountMatch(rows, names: names, excludedLabels: markers, excluded: { _ in false },
                                supportsPress: supportsPress)
    }

    static func accountWindowRoots<Node: Hashable>(
        _ windows: [Node], panel: Node, beforeExpansion: Set<Node>
    ) -> [Node] {
        // The account list can appear inside the existing panel or in a new window.
        windows.filter { $0 == panel || !beforeExpansion.contains($0) }
    }

    static func hasAccountPressBudget(from start: ContinuousClock.Instant, until deadline: ContinuousClock.Instant) -> Bool {
        start.duration(to: deadline) >= .milliseconds(300)
    }

    private static let moduleTitles = localized("Fast User Switching", table: "ControlCenterDisplayableModule",
                                               alternatives: ["Cambio rápido de usuario"])
    private static let shortModuleTitles = localized("User", table: "Users", alternatives: ["Usuario"])
    private static let accountExclusions = localized("Login Window…", table: "Users",
                                                     alternatives: ["Ventana de inicio de sesión…"])
        .union(localized("Users & Groups Settings…", table: "Users",
                         alternatives: ["Ajustes de usuarios y grupos…", "Configuración de Usuarios y grupos…"]))

    private static func localized(_ key: String, table: String, alternatives: [String]) -> Set<String> {
        var labels = [key] + alternatives
        if let bundle = Bundle(path: "/System/Library/CoreServices/ControlCenter.app") {
            labels.append(bundle.localizedString(forKey: key, value: nil, table: table))
            if #available(macOS 15.4, *) {
                let languages = Locale.preferredLanguages.map { Locale.Language(identifier: $0) }
                labels.append(bundle.localizedString(forKey: key, value: nil, table: table, localizations: languages))
            }
        }
        return Set(labels.map(normalized))
    }

    private static let dumpLock = NSLock()
    private static var didDump = false

    private let searchBy: ContinuousClock.Instant
    private let isCancelled: () -> Bool
    private let log: (String) -> Void
    private var step = "menu item"

    private struct Panel {
        let item: AXUIElement
        let applications: [AXUIElement]
        let originalWindows: Set<AXUIElement>
        let originalMenus: Set<AXUIElement>
        var pid: pid_t
        var module: AXUIElement?
    }
    private var panel: Panel?

    init(isCancelled: @escaping () -> Bool, log: @escaping (String) -> Void) {
        self.searchBy = .now + .seconds(2)
        self.isCancelled = isCancelled
        self.log = log
    }

    /// Returns the result of the sole account press. A timed-out message may still have been delivered.
    func pressAccount(shortName: String, fullName: String) throws -> AccountPress {
        guard AXIsProcessTrusted() else { throw failure("Accessibility permission unavailable") }
        let apps = NSWorkspace.shared.runningApplications
        guard let centerApp = apps.first(where: { $0.bundleIdentifier == Self.controlCenterBundleID }) else {
            throw failure("ControlCenter is not running")
        }
        let agentApp = apps.first { $0.bundleIdentifier == Self.menuBarAgentBundleID ||
            ($0.bundleIdentifier == nil && $0.localizedName == "MenuBarAgent") }
        let center = AXUIElementCreateApplication(centerApp.processIdentifier)
        let agent = agentApp.map { AXUIElementCreateApplication($0.processIdentifier) }
        let applications = [center, agent].compactMap { $0 }
        let existingWindows = try applications.flatMap { try windows($0) }
        let originalWindows = Set(existingWindows)
        var menuRoots: [AXUIElement] = []
        for app in applications {
            if let bar = try elementAttribute(app, "AXExtrasMenuBar") { menuRoots.append(bar) }
        }
        // The 27.2 layout also exposes menu items inside the menu bar window groups.
        for window in existingWindows {
            for child in try children(window) where try role(child) == kAXGroupRole {
                menuRoots.append(child)
            }
        }
        let allowedProcesses = Set([centerApp.processIdentifier, agentApp?.processIdentifier].compactMap { $0 })
        let menu = try Self.walk(menuRoots, maxDepth: 6) { node in
            // Some MenuBarAgent children are AXApplication placeholders or buttons owned by other apps.
            var pid: pid_t = 0
            guard AXUIElementGetPid(node, &pid) == .success, allowedProcesses.contains(pid) else { return (Labels(), []) }
            let (labels, children) = try self.readNode(node)
            let stop = [kAXApplicationRole, kAXMenuRole, kAXMenuBarItemRole, kAXButtonRole].contains(labels.role)
            return (labels, stop ? [] : children)
        }
        guard menu.complete else { throw failure("menu bar search reached its node limit") }
        let items = menu.visits.filter { $0.labels.enabled &&
            ($0.labels.role == kAXMenuBarItemRole || $0.labels.role == kAXButtonRole) }
        let userItem = items.first { $0.labels.identifier == Self.userExtraID }
        guard let item = userItem ?? items.first(where: { $0.labels.identifier == Self.controlCenterID }) else {
            throw failure("neither menu bar item was found")
        }
        let dedicatedExtra = userItem != nil
        step = dedicatedExtra ? "user menu" : "Control Center panel"
        let priorMenu = try elementAttribute(item.node, kAXShownMenuUIElementAttribute)
        guard priorMenu == nil else { throw failure("panel was already open") }
        let originalMenus = try Set(childMenus(item.node))
        let result = try press(item.node)
        if result == .success || result == .cannotComplete {
            panel = Panel(item: item.node, applications: dedicatedExtra ? applications : [center],
                          originalWindows: originalWindows, originalMenus: originalMenus,
                          pid: centerApp.processIdentifier)
        }
        guard result == .success else { throw failure("AXPress returned \(result.rawValue)") }

        var expansion: (window: AXUIElement, module: AXUIElement, before: Set<AXUIElement>)?
        if !dedicatedExtra {
            let window = try waitForWindow(in: center, excluding: originalWindows)
            step = "user module"
            let found = try waitForSelection(roots: { [window] }) {
                try Self.moduleMatch($0, supportsPress: self.supportsPress)
            }
            panel?.module = found
            expansion = (window, found, try Set(windows(center)))
            let result = try press(found)
            guard result == .success else { throw failure("AXPress returned \(result.rawValue)") }
        }

        step = "account"
        let account = try waitForSelection(roots: {
            if dedicatedExtra {
                guard let panel = self.panel else { return [] }
                let roots = try self.panelSurfaces(panel)
                var pid: pid_t = 0
                if let root = roots.first, AXUIElementGetPid(root, &pid) == .success, allowedProcesses.contains(pid) {
                    self.panel?.pid = pid
                }
                return roots
            }
            guard let expansion else { return [] }
            var roots = try Self.accountWindowRoots(self.windows(center), panel: expansion.window, beforeExpansion: expansion.before)
            roots.append(expansion.module)
            if let shown = try self.elementAttribute(expansion.module, kAXShownMenuUIElementAttribute) { roots.append(shown) }
            return roots
        }, select: { tree in
            try Self.accountListMatch(tree, names: [shortName, fullName], supportsPress: self.supportsPress)
        })
        guard try prepare(account) else { return .rejected(.invalidUIElement) }
        guard !isCancelled() else { throw failure("cancelled") }
        let started = ContinuousClock.now
        guard Self.hasAccountPressBudget(from: started, until: searchBy) else {
            throw failure("less than 300 ms remaining before account AXPress")
        }
        return AccountPress(started: started, result: AXUIElementPerformAction(account, kAXPressAction as CFString))
    }

    /// Escape goes to the panel's process, never to whichever app now has focus.
    func closePanel() {
        guard let panel else { return }
        self.panel = nil
        let start = ContinuousClock.now
        let deadline = start + .milliseconds(500)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)
            event?.flags = []
            event?.postToPid(panel.pid)
        }

        step = "panel dismissal"
        do {
            Thread.sleep(forTimeInterval: 0.075)
            let remaining = try panelSurfaces(panel, by: start + .milliseconds(250))
            guard let surface = remaining.first else { return }
            let cancel = try perform(kAXCancelAction, on: surface, by: start + .milliseconds(350))
            if cancel == .actionUnsupported || cancel == .notImplemented {
                // Only toggle the same item if its one remaining surface is still open.
                if remaining.count == 1, try panelSurfaces(panel, by: start + .milliseconds(410)) == [surface] {
                    _ = try perform(kAXPressAction, on: panel.item, by: start + .milliseconds(450))
                }
            }
            if ContinuousClock.now + .milliseconds(40) < deadline { Thread.sleep(forTimeInterval: 0.04) }
            guard try panelSurfaces(panel, by: deadline).isEmpty else {
                throw failure("panel still open")
            }
        } catch {
            log("switch user: Control Center closure not verified at \(error)")
        }
    }

    private func panelSurfaces(_ panel: Panel, by deadline: ContinuousClock.Instant? = nil) throws -> [AXUIElement] {
        let triggers = [panel.item, panel.module].compactMap { $0 }
        let shown = try triggers.compactMap { try elementAttribute($0, kAXShownMenuUIElementAttribute, by: deadline) }
        let menuChildren = try childMenus(panel.item, by: deadline).filter { !panel.originalMenus.contains($0) }
        let panelWindows = try panel.applications.flatMap { try windows($0, by: deadline) }
            .filter { !panel.originalWindows.contains($0) }
        var seen = Set<AXUIElement>()
        return (shown + menuChildren + panelWindows).filter { seen.insert($0).inserted }
    }

    static func moduleMatch<Node>(_ tree: Tree<Node>, supportsPress: (Node) throws -> Bool) rethrows -> Match<Node> {
        guard tree.complete else { return .missing }
        var exact = [Node]()
        var identified = [Node]()
        var titled = [Node]()
        for visit in tree.visits {
            let labels = visit.labels
            let id = labels.identifier.lowercased()
            let texts = Set([labels.title, labels.description].map(Self.normalized)).subtracting([""])
            let allTexts = Set(labels.accountLabels.map(Self.normalized)).subtracting([""])
            guard labels.enabled, allTexts.isDisjoint(with: Self.accountExclusions),
                  !["login", "settings", "preferences"].contains(where: { id.contains($0) }) else { continue }
            let hasTitle = !texts.isDisjoint(with: Self.moduleTitles)
            // A user-related identifier can also belong to an account row. A generic ID needs a
            // module label or a module-specific name before it can be pressed.
            let moduleIdentifier = id.contains("user") && (hasTitle ||
                !texts.isDisjoint(with: Self.shortModuleTitles) ||
                (allTexts.isEmpty && ["switch", "module"].contains(where: { id.contains($0) })))
            guard id == Self.moduleID || moduleIdentifier || hasTitle,
                  try labels.role == kAXButtonRole || supportsPress(visit.node) else { continue }
            if id == Self.moduleID { exact.append(visit.node) }
            else if moduleIdentifier { identified.append(visit.node) }
            if hasTitle { titled.append(visit.node) }
        }
        if exact.count == 1 { return .unique(exact[0]) }
        if exact.count > 1 { return .ambiguous }
        if identified.count == 1 { return .unique(identified[0]) }
        if titled.count == 1 { return .unique(titled[0]) }
        return identified.isEmpty && titled.isEmpty ? .missing : .ambiguous
    }

    private func waitForWindow(in app: AXUIElement, excluding previous: Set<AXUIElement>) throws -> AXUIElement {
        repeat {
            let new = try windows(app).filter { !previous.contains($0) }
            if new.count == 1 { return new[0] }
            if new.count > 1 { throw failure("multiple new ControlCenter windows") }
        } while pauseForUI()
        throw failure(isCancelled() ? "cancelled" : "no new ControlCenter window")
    }

    private func waitForSelection(
        roots: () throws -> [AXUIElement], select: (Tree<AXUIElement>) throws -> Match<AXUIElement>
    ) throws -> AXUIElement {
        var tree = Tree<AXUIElement>()
        repeat {
            tree = try Self.walk(roots(), read: readNode)
            switch try select(tree) {
            case .unique(let element): return element
            case .ambiguous:
                dump(tree)
                throw failure("multiple matches")
            case .missing: break
            }
        } while tree.complete && pauseForUI()
        if isCancelled() { throw failure("cancelled") }
        dump(tree)
        throw failure(tree.complete ? "no match" : "search reached its node limit")
    }

    private func pauseForUI() -> Bool {
        let pause = min(.milliseconds(50), ContinuousClock.now.duration(to: searchBy))
        guard pause > .zero, !isCancelled() else { return false }
        let duration = pause.components
        Thread.sleep(forTimeInterval: Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
        // Leave time to inspect the next tree before starting another poll.
        return ContinuousClock.now + .milliseconds(20) < searchBy && !isCancelled()
    }

    private func failure(_ reason: String) -> Failure { Failure(step: step, reason: reason) }

    private func prepare(_ element: AXUIElement, by deadline: ContinuousClock.Instant? = nil) throws -> Bool {
        guard deadline != nil || !isCancelled() else { throw failure("cancelled") }
        let remaining = ContinuousClock.now.duration(to: deadline ?? searchBy).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard seconds > 0.001 else { throw failure("AX time limit reached") }
        let result = AXUIElementSetMessagingTimeout(element, Float(min(0.5, seconds)))
        if result == .invalidUIElement { return false }
        guard result == .success else { throw failure("AX messaging timeout setup returned \(result.rawValue)") }
        return true
    }

    private func press(_ element: AXUIElement) throws -> AXError {
        try perform(kAXPressAction, on: element)
    }

    private func perform(_ action: String, on element: AXUIElement,
                         by deadline: ContinuousClock.Instant? = nil) throws -> AXError {
        guard try prepare(element, by: deadline) else { return .invalidUIElement }
        guard deadline != nil || !isCancelled() else { throw failure("cancelled") }
        return AXUIElementPerformAction(element, action as CFString)
    }

    private func supportsPress(_ element: AXUIElement) throws -> Bool {
        guard try prepare(element) else { return false }
        var actions: CFArray?
        let result = AXUIElementCopyActionNames(element, &actions)
        if result == .noValue || result == .notImplemented || result == .invalidUIElement { return false }
        guard result == .success else { throw failure("AX actions returned \(result.rawValue)") }
        return (actions as? [String])?.contains(kAXPressAction) == true
    }

    private func attribute(_ element: AXUIElement, _ attribute: String,
                           by deadline: ContinuousClock.Instant? = nil) throws -> CFTypeRef? {
        guard try prepare(element, by: deadline) else { return nil }
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if result == .noValue || result == .attributeUnsupported || result == .notImplemented ||
            result == .invalidUIElement { return nil }
        guard result == .success else { throw failure("\(attribute) returned \(result.rawValue)") }
        return value
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String,
                                  by deadline: ContinuousClock.Instant? = nil) throws -> AXUIElement? {
        guard let value = try attribute(element, name, by: deadline),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func children(_ element: AXUIElement, by deadline: ContinuousClock.Instant? = nil) throws -> [AXUIElement] {
        try attribute(element, kAXChildrenAttribute, by: deadline) as? [AXUIElement] ?? []
    }

    private func role(_ element: AXUIElement, by deadline: ContinuousClock.Instant? = nil) throws -> String {
        try attribute(element, kAXRoleAttribute, by: deadline) as? String ?? ""
    }

    private func childMenus(_ element: AXUIElement, by deadline: ContinuousClock.Instant? = nil) throws -> [AXUIElement] {
        try children(element, by: deadline).filter { try role($0, by: deadline) == kAXMenuRole }
    }

    private func windows(_ app: AXUIElement, by deadline: ContinuousClock.Instant? = nil) throws -> [AXUIElement] {
        try attribute(app, kAXWindowsAttribute, by: deadline) as? [AXUIElement] ?? []
    }

    private static let nodeAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute,
                                         kAXTitleAttribute, kAXDescriptionAttribute, "AXAttributedDescription",
                                         kAXEnabledAttribute, kAXChildrenAttribute]

    private func readNode(_ element: AXUIElement) throws -> (Labels, [AXUIElement]) {
        guard try prepare(element) else { return (Labels(), []) }
        var values: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(element, Self.nodeAttributes as CFArray, [], &values)
        if result == .invalidUIElement { return (Labels(), []) }
        guard result == .success, let values = values as? [Any], values.count == Self.nodeAttributes.count else {
            throw failure("AX node attributes returned \(result.rawValue)")
        }
        for value in values {
            let ref = value as CFTypeRef
            guard CFGetTypeID(ref) == AXValueGetTypeID() else { continue }
            let axValue = ref as! AXValue
            var error = AXError.success
            guard AXValueGetType(axValue) == .axError, AXValueGetValue(axValue, .axError, &error) else { continue }
            if error == .invalidUIElement { return (Labels(), []) }
            guard error == .noValue || error == .attributeUnsupported || error == .notImplemented else {
                throw failure("AX node attribute returned \(error.rawValue)")
            }
        }
        let attributed = (values[5] as? NSAttributedString)?.string ?? (values[5] as? String ?? "")
        let labels = Labels(role: values[0] as? String ?? "", subrole: values[1] as? String ?? "",
                            identifier: values[2] as? String ?? "", title: values[3] as? String ?? "",
                            description: values[4] as? String ?? "", attributedDescription: attributed,
                            enabled: values[6] as? Bool ?? true)
        return (labels, values[7] as? [AXUIElement] ?? [])
    }

    private func dump(_ tree: Tree<AXUIElement>) {
        guard !tree.visits.isEmpty, Self.dumpLock.withLock({
            guard !Self.didDump else { return false }
            Self.didDump = true
            return true
        }) else { return }
        // Labels and identifiers can contain account names. Only include known system strings verbatim.
        let ids = [Self.userExtraID, Self.controlCenterID, Self.moduleID]
        let systemLabels = Self.moduleTitles.union(Self.shortModuleTitles).union(Self.accountExclusions)
        func field(_ value: String, safe: Bool) -> String {
            if value.isEmpty { return "-" }
            return safe ? value.debugDescription : "[redacted]"
        }
        let lines = tree.visits.lazy.filter { $0.depth <= 6 }.prefix(119).map { visit in
            let a = visit.labels
            let title = field(a.title, safe: systemLabels.contains(Self.normalized(a.title)))
            let description = field(a.description, safe: systemLabels.contains(Self.normalized(a.description)))
            let id = field(a.identifier, safe: ids.contains(a.identifier))
            let role = field(a.role, safe: a.role.hasPrefix("AX"))
            let subrole = field(a.subrole, safe: a.subrole.hasPrefix("AX"))
            return "\(String(repeating: " ", count: visit.depth))role=\(role) subrole=\(subrole) id=\(id) title=\(title) description=\(description)"
        }
        log("switch user: Control Center AX tree at \(step)\n" + lines.joined(separator: "\n"))
    }
}

import SwiftUI
import AppKit
import Combine
import Darwin


/// Space on the user's data volume. `available` includes purgeable space (caches macOS frees on demand), the same
/// number System Settings shows; the free figure, percentage and level count only what is free right now.
struct DiskInfo: Equatable {
    var total: Int64
    var available: Int64
    var purgeable: Int64

    var freeFraction: Double { total > 0 ? min(1, max(0, Double(freeBytes) / Double(total))) : 0 }
    var freePercent: Int { Int((freeFraction * 100).rounded()) }
    var usedBytes: Int64 { max(0, total - available) }
    /// Free right now: not counting purgeable space, so `usedBytes + purgeable + freeBytes` is `total`.
    var freeBytes: Int64 { max(0, available - purgeable) }
    var level: SystemLevel {
        let fraction = freeFraction
        if fraction < 0.10 { return .critical }
        if fraction < 0.20 { return .attention }
        return .normal
    }

    /// One reading from the system. Each call asks macOS for the purgeable-space figure, which is expensive and
    /// noisy in the system log: go through `DiskSpaceCache` instead of calling this.
    static func measure() -> DiskInfo? {
        let url = FileManager.default.homeDirectoryForCurrentUser
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let v = try? url.resourceValues(forKeys: keys), let total = v.volumeTotalCapacity, total > 0 else { return nil }
        let raw = Int64(v.volumeAvailableCapacity ?? 0)
        let available = v.volumeAvailableCapacityForImportantUsage ?? raw
        return DiskInfo(total: Int64(total), available: max(available, raw), purgeable: max(0, available - raw))
    }
}

/// Shares one free-space reading between every caller. A reading is reused for 30 s (5 s while a cleanup is
/// deleting, so the numbers follow the deletion). The system is asked outside the lock, so marking a deletion
/// or invalidating never waits for a measurement; a caller that arrives while one is running gets the previous
/// value instead of starting a second query. `fresh()` (background threads) waits for a reading taken after the
/// call, for when the owner needs the real figure now. Never call it from a SwiftUI body.
final class DiskSpaceCache: @unchecked Sendable {
    static let idleAge: TimeInterval = 30
    static let activeAge: TimeInterval = 5
    static let shared = DiskSpaceCache()

    private let condition = NSCondition()
    private let clock: () -> Date
    private let reader: () -> DiskInfo?
    private var cached: (info: DiskInfo?, readAt: Date, sequence: Int)?
    private var lastSequence = 0
    private var deleting = false
    private var readCount = 0
    private var measuring = false
    private var generation = 0
    private var callbacks: [UUID: (Reading) -> Void] = [:]

    /// A reading and the order it was started in: a later-started measurement has a higher `sequence`, so a
    /// publisher can drop a result that is older than one it already showed.
    struct Reading {
        let info: DiskInfo?
        let sequence: Int
    }

    init(clock: @escaping () -> Date = Date.init, reader: @escaping () -> DiskInfo? = DiskInfo.measure) {
        self.clock = clock
        self.reader = reader
    }

    /// How many times the system was asked (diagnostics and tests).
    var reads: Int { condition.withLock { readCount } }

    /// True while a cleanup deletes: readings are then allowed to be 5 s old instead of 30 s.
    var deletionInProgress: Bool {
        get { condition.withLock { deleting } }
        set { condition.withLock { deleting = newValue } }
    }

    private func isFresh(at now: Date, maxAge: TimeInterval? = nil) -> Bool {
        guard let cached else { return false }
        let limit = maxAge ?? (deleting ? Self.activeAge : Self.idleAge)
        // A failed reading is retried sooner than a good one, but never in a tight loop.
        let allowed = cached.info == nil ? min(limit, Self.activeAge) : limit
        return now.timeIntervalSince(cached.readAt) < allowed && now >= cached.readAt
    }

    /// The last reading if it is young enough, otherwise a new one. While another caller is measuring, the
    /// previous (possibly older, possibly nil) value is returned at once. `maxAge` overrides the default.
    func current(maxAge: TimeInterval? = nil) -> DiskInfo? {
        condition.lock()
        let now = clock()
        if isFresh(at: now, maxAge: maxAge) {
            let info = cached?.info
            condition.unlock()
            return info
        }
        if measuring {
            let stale = cached?.info
            condition.unlock()
            return stale
        }
        measuring = true
        let epoch = generation
        lastSequence += 1
        let sequence = lastSequence
        condition.unlock()
        return measure(startedAt: now, epoch: epoch, sequence: sequence).info
    }

    /// Returns the cached reading immediately. If it needs refreshing, calls back on main when it is ready.
    func currentAsync(subscriber: UUID = UUID(), _ updated: @escaping (Reading) -> Void) -> Reading? {
        condition.withLock {
            let now = clock()
            if !isFresh(at: now) {
                callbacks[subscriber] = updated
                if !measuring { scheduleMeasurement(startedAt: now) }
            }
            return cached.map { Reading(info: $0.info, sequence: $0.sequence) }
        }
    }

    /// Called with the condition held.
    private func scheduleMeasurement(startedAt: Date) {
        measuring = true
        lastSequence += 1
        let epoch = generation, sequence = lastSequence
        DispatchQueue.global(qos: .utility).async {
            _ = self.measure(startedAt: startedAt, epoch: epoch, sequence: sequence)
        }
    }

    private func deliver() {
        let delivery: (Reading, [(Reading) -> Void])? = condition.withLock {
            guard !callbacks.isEmpty, !measuring else { return nil }
            guard let cached else {
                // An invalidation arrived after the reader finished but before main could publish it.
                scheduleMeasurement(startedAt: clock())
                return nil
            }
            let delivery = (Reading(info: cached.info, sequence: cached.sequence), Array(callbacks.values))
            callbacks.removeAll()
            return delivery
        }
        if let (reading, callbacks) = delivery {
            for update in callbacks { update(reading) }
        }
    }

    /// A reading that started after this call. Waits for one in flight, then measures if that one is too old.
    func fresh() -> DiskInfo? { freshReading().info }

    /// `fresh()` with the order the measurement was started in.
    func freshReading() -> Reading {
        let requested = clock()
        condition.lock()
        while true {
            if let cached, cached.readAt >= requested {
                condition.unlock()
                return Reading(info: cached.info, sequence: cached.sequence)
            }
            if measuring {
                condition.wait()
                continue
            }
            measuring = true
            let epoch = generation
            lastSequence += 1
            let sequence = lastSequence
            condition.unlock()
            return measure(startedAt: clock(), epoch: epoch, sequence: sequence)
        }
    }

    /// The next `current()` reads again (the free space just changed, for example after a cleanup).
    func invalidate() {
        condition.withLock {
            cached = nil
            generation += 1
        }
    }

    private func measure(startedAt: Date, epoch: Int, sequence: Int) -> Reading {
        let info = reader()
        condition.lock()
        readCount += 1
        // A reading that began before an `invalidate()` may predate the change it was invalidated for.
        if epoch == generation { cached = (info, startedAt, sequence) }
        measuring = false
        if !callbacks.isEmpty {
            if epoch == generation { DispatchQueue.main.async { self.deliver() } }
            else { scheduleMeasurement(startedAt: clock()) }
        }
        condition.broadcast()
        condition.unlock()
        return Reading(info: info, sequence: sequence)
    }
}

/// Warning colors only when space is short; otherwise the tray stays monochrome.
func diskTint(_ d: DiskInfo) -> Color {
    let level = d.level
    return level == .normal ? StatusColor.color(.normal).opacity(0.85) : StatusColor.color(StatusTone(level))
}

struct DiskFolder: Identifiable, Equatable {
    let path: String
    let name: String
    let symbol: String
    var bytes: Int64?
    /// Some files could not be read (permissions), so the real size is at least `bytes`.
    var partial = false
    var network = false
    /// Sub-paths skipped while measuring (they are listed as their own rows).
    var excluding: [String] = []
    var id: String { path }
}

/// Measures a short list of folders where developer tools and AI agents pile up data. Runs in the background
/// only while the storage panel is opened (at most once every 10 minutes). It also measures /Users/Shared, the
/// other user accounts' home folders (what their permissions let this user read) and the rest of the user's own
/// folder (Documents, Downloads, Desktop...; macOS asks permission once per protected folder). The panel adds a
/// last "Sistema y otros" row (used space minus everything measured) so the rows add up to the used space.
final class DiskService: ObservableObject {
    static let shared = DiskService()
    @Published private(set) var folders: [DiskFolder] = []
    @Published private(set) var scanning = false
    private var lastScan = Date.distantPast
    private var lastExtra: [String] = []
    private var scan: ModuleCancellation?

    static func remainder(used: Int64, folders: [DiskFolder]) -> Int64? {
        guard !folders.isEmpty else { return nil }
        var remaining = used
        for folder in folders where !folder.network {
            guard let bytes = folder.bytes else { return nil }
            remaining = max(0, remaining - bytes)
        }
        return remaining
    }

    static func extraPath(_ path: String, home: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        let expanded: String
        if trimmed == "~" || trimmed.hasPrefix("~/") {
            expanded = home + trimmed.dropFirst()
        } else {
            expanded = (trimmed as NSString).expandingTildeInPath
        }
        guard !expanded.isEmpty else { return nil }
        let normalized = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
            : (expanded as NSString).standardizingPath
        return normalized.isEmpty || normalized == home ? nil : normalized
    }

    static func exclusions(for path: String, among paths: [String]) -> [String] {
        let prefix = path == "/" ? path : path + "/"
        return paths.filter { $0 != path && $0.hasPrefix(prefix) }
    }

    static func isNetworkPath(_ path: String, mounts: [(path: String, local: Bool)]) -> Bool {
        let mount = mounts.filter {
            path == $0.path || path.hasPrefix($0.path == "/" ? "/" : $0.path + "/")
        }.max { $0.path.count < $1.path.count }
        return mount?.local == false
    }

    private static func mounts() -> [(path: String, local: Bool)] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        defer { free(buffer) }
        guard count > 0, let buffer else { return [] }
        return UnsafeBufferPointer(start: buffer, count: Int(count)).compactMap { record in
            let path = withUnsafeBytes(of: record.f_mntonname) {
                String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
            }
            return path.map { ($0, record.f_flags & UInt32(MNT_LOCAL) != 0) }
        }
    }

    static func candidates(extra: [String]) -> [DiskFolder] {
        let h = (NSHomeDirectory() as NSString).standardizingPath
        let builtin: [(String, String, String)] = [
            ("/Applications", tx("Applications", "Aplicaciones"), "app.fill"),
            (h + "/Library/Developer", tx("Xcode and simulators", "Xcode y simuladores"), "hammer.fill"),
            (h + "/Library/Caches", tx("Caches", "Cachés"), "tray.full.fill"),
            (h + "/Library/Application Support", tx("App data", "Datos de apps"), "folder.fill"),
            (h + "/.claude", "Claude Code", "sparkles"),
            (h + "/.codex", "Codex", "sparkles"),
            (h + "/.npm", "npm", "shippingbox.fill"),
            (h + "/.cache", "~/.cache", "shippingbox.fill"),
            (h + "/.cargo", "Cargo", "shippingbox.fill"),
            (h + "/.gradle", "Gradle", "shippingbox.fill"),
            (h + "/.bun", "Bun", "shippingbox.fill"),
            ("/opt/homebrew", "Homebrew", "mug.fill"),
        ]
        let mounts = Self.mounts()
        var seen: Set<String> = [h]
        var out: [DiskFolder] = []
        func add(_ path: String, _ name: String, _ symbol: String) {
            let network = isNetworkPath(path, mounts: mounts)
            let p = network ? path : (path as NSString).standardizingPath
            guard !seen.contains(p) else { return }
            if !network {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { return }
            }
            seen.insert(p); out.append(DiskFolder(path: p, name: name, symbol: symbol, bytes: nil, network: network))
        }
        for (p, n, s) in builtin { add(p, n, s) }
        add("/Users/Shared", tx("Shared (/Users/Shared)", "Compartido (/Users/Shared)"), "person.2.fill")
        // Other macOS user accounts on this Mac (e.g. a work session): their folders count against the same disk.
        let me = (h as NSString).lastPathComponent
        let others = (try? FileManager.default.contentsOfDirectory(atPath: "/Users")) ?? []
        for u in others.sorted() where u != "Shared" && u != me && !u.hasPrefix(".") && u != "Guest" {
            add("/Users/" + u, tx("Account: ", "Sesión: ") + u, "person.fill")
        }
        for e in extra {
            if let p = extraPath(e, home: h) {
                add(p, (p as NSString).lastPathComponent, "folder.badge.gearshape")
            }
        }
        // Everything else in the user's own folder (Documents, Downloads, Desktop, Movies...), so the list adds up.
        // Reading those folders makes macOS ask for permission once each.
        out.append(DiskFolder(path: h, name: tx("Your home folder (rest)", "Tu carpeta personal (resto)"), symbol: "house.fill", bytes: nil))
        let paths = out.map(\.path)
        for i in out.indices { out[i].excluding = exclusions(for: out[i].path, among: paths) }
        return out
    }

    /// Each scan charges a linked file to its first row in the list, regardless of scan order.
    final class HardLinks: @unchecked Sendable {
        private let lock = NSLock()
        private struct FileID: Hashable {
            let device: dev_t
            let inode: ino_t
        }
        private var owners: [FileID: Int] = [:]
        private var deductions: [Int: Int64] = [:]
        @MainActor var measured: [Int: Int64] = [:]

        func count(_ url: URL, bytes: Int64, row: Int) -> Bool {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return true }
            let id = FileID(device: info.st_dev, inode: info.st_ino)
            return lock.withLock {
                if let previous = owners[id] {
                    guard row < previous else { return false }
                    deductions[previous, default: 0] += bytes
                }
                owners[id] = row
                return true
            }
        }

        func adjustments() -> [Int: Int64] { lock.withLock { deductions } }
    }

    /// Allocated size on disk of everything under `path`, and whether some of it could not be read.
    static func size(of path: String, excluding: [String] = [], cancel: ModuleCancellation? = nil,
                     links: HardLinks = HardLinks(), row: Int = 0) -> (bytes: Int64, partial: Bool) {
        guard cancel?.isCancelled != true else { return (0, true) }
        // Match the enumerator's spelling of linked ancestors, keeping a final symlink as its own entry.
        let skip = Set(excluding.map { excluded in
            let url = URL(fileURLWithPath: excluded, isDirectory: true)
            return (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? excluded
        })
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isDirectoryKey, .linkCountKey]
        var partial = false
        guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: path, isDirectory: true), includingPropertiesForKeys: Array(keys),
                                                     options: [], errorHandler: { _, _ in partial = true; return true }) else { return (0, true) }
        var total: Int64 = 0
        for case let u as URL in e {
            if cancel?.isCancelled == true { return (total, true) }
            if !skip.isEmpty, skip.contains(u.path) {
                if u.hasDirectoryPath { e.skipDescendants() }
                continue
            }
            guard let v = try? u.resourceValues(forKeys: keys), v.isDirectory != true else { continue }
            let bytes = Int64(v.totalFileAllocatedSize ?? 0)
            if bytes > 0, (v.linkCount ?? 1) > 1,
               !links.count(u, bytes: bytes, row: row) { continue }
            total += bytes
        }
        return (total, partial)
    }

    func stop() {
        if scanning { lastScan = .distantPast }
        scan?.cancel()
        scan = nil
        scanning = false
    }

    /// Cleanup changed the filesystem, so a scan started before deletion cannot supply the breakdown.
    func invalidateMeasurements() {
        stop()
        lastScan = .distantPast
        folders = []
    }

    /// Call on the main thread. Publishes the folder list at once (so the panel has its final height) and
    /// fills in the sizes as each folder finishes.
    func refresh(extra: [String], force: Bool = false) {
        // Only while the Disk item is shown.
        guard ModuleRegistry.shared.tray.isServiceRunning(.disk) else { return }
        let fresh = Date().timeIntervalSince(lastScan) < 600 && extra == lastExtra && !folders.isEmpty
        if fresh && !force { return }
        lastScan = Date(); lastExtra = extra
        scan?.cancel()
        let scan = ModuleCancellation()
        self.scan = scan
        let old = Dictionary(folders.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var list = Self.candidates(extra: extra)
        for i in list.indices {
            guard let previous = old[list[i].path], previous.excluding == list[i].excluding,
                  previous.network == list[i].network else { continue }
            list[i].bytes = previous.bytes
            list[i].partial = previous.partial
        }
        folders = list
        scanning = true
        let paths = list.map(\.path)
        let skips = Dictionary(list.map { ($0.path, $0.excluding) }, uniquingKeysWith: { a, _ in a })
        let started = Date()
        let group = DispatchGroup()
        let links = HardLinks()
        for (row, p) in paths.enumerated() {
            DispatchQueue.global(qos: .utility).async(group: group) {
                let r = Self.size(of: p, excluding: skips[p] ?? [], cancel: scan, links: links, row: row)
                DispatchQueue.main.async {
                    guard self.scan === scan else { return }
                    links.measured[row] = r.bytes
                    self.folders[row].bytes = r.bytes
                    self.folders[row].partial = r.partial
                    for (index, deduction) in links.adjustments() {
                        guard let bytes = links.measured[index] else { continue }
                        let adjusted = max(0, bytes - deduction)
                        if self.folders[index].bytes != adjusted { self.folders[index].bytes = adjusted }
                    }
                }
            }
        }
        group.notify(queue: .main) {
            guard self.scan === scan else { return }
            self.scan = nil
            self.scanning = false
            log("disk: measured \(paths.count) folders in \(Int(Date().timeIntervalSince(started))) s")
        }
    }
}

struct DiskBar: View {
    let info: DiskInfo
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let t = max(1, Double(info.total))
            let used = geo.size.width * Double(info.usedBytes) / t
            let purge = geo.size.width * Double(info.purgeable) / t
            HStack(spacing: 1.5) {
                RoundedRectangle(cornerRadius: 3).fill(color).frame(width: max(2, used))
                if info.purgeable > 0 {
                    RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.38)).frame(width: max(2, purge))
                }
                RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.14))
            }
        }
        .frame(height: 12)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

struct DiskPane: View {
    @ObservedObject var model: TaskbarModel
    @ObservedObject private var service = DiskService.shared
    @ObservedObject private var store = ConfigStore.shared
    @Environment(\.themeAccent) private var accent

    private let rowHeight: CGFloat = 34

    private var sorted: [DiskFolder] {
        service.folders.sorted { ($0.bytes ?? -1) > ($1.bytes ?? -1) }
    }

    /// What the measured folders do not explain: macOS itself, system data, the Trash and anything not listed.
    /// Shown last so that the rows add up to the used space.
    private var remainder: DiskFolder? {
        guard let d = model.disk, let bytes = DiskService.remainder(used: d.usedBytes, folders: service.folders) else { return nil }
        return DiskFolder(path: "", name: tx("System and others (not measured)", "Sistema y otros (no medido)"), symbol: "gearshape.2.fill", bytes: bytes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Header(title: tx("Storage", "Almacenamiento"))
            if let d = model.disk {
                let level = d.level
                let color = level == .normal ? accent : StatusColor.color(StatusTone(level))
                VStack(alignment: .leading, spacing: 2) {
                    Text(tx("\(diskBytes(d.freeBytes)) free", "\(diskBytes(d.freeBytes)) libres")).font(.system(size: 20, weight: .semibold))
                    Text(tx("of \(diskBytes(d.total)) · \(d.freePercent)% free", "de \(diskBytes(d.total)) · \(d.freePercent)% libre")).font(.system(size: 12)).flyoutSecondary()
                }
                DiskBar(info: d, color: color)
                HStack(spacing: 14) {
                    legend(color, tx("Used", "Usado"), d.usedBytes)
                    if d.purgeable > 0 { legend(color.opacity(0.38), tx("Purgeable", "Liberable"), d.purgeable) }
                    legend(Color.primary.opacity(0.18), tx("Free", "Libre"), d.freeBytes)
                }
                if d.purgeable > 0 {
                    Text(tx("macOS can clear the purgeable space when it needs it. It isn't free yet.",
                            "macOS puede borrar lo liberable cuando lo necesite. Todavía no está libre."))
                        .font(.system(size: 11)).flyoutSecondary().fixedSize(horizontal: false, vertical: true)
                }
                if level != .normal {
                    Label(tx("Space is running low. Start with the biggest items in the list.", "Queda poco espacio. Empieza por lo más grande de la lista."), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                SystemLoadingPulse {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 5) {
                            SystemSkeletonMark().frame(width: 150, height: 22)
                            SystemSkeletonMark().frame(width: 110, height: 10)
                        }
                        SystemSkeletonMark().frame(height: 12)
                        SystemSkeletonMark().frame(width: 220, height: 10)
                    }
                }
            }
            Divider()
            HStack {
                Text(tx("Where the space goes", "Dónde se va el espacio")).font(.system(size: 12, weight: .semibold)).flyoutSecondary()
                Spacer()
            }
            ScrollView {
                VStack(spacing: 0) {
                    let top = Double(sorted.first?.bytes ?? 1)
                    ForEach(sorted) { f in folderRow(f, top: max(1, top)) }
                    if let r = remainder { folderRow(r, top: max(1, top)) }
                    else if !service.folders.isEmpty { folderRow(DiskFolder(path: "", name: tx("System and others (not measured)", "Sistema y otros (no medido)"), symbol: "gearshape.2.fill", bytes: nil), top: 1) }
                }
            }
            .frame(height: min(CGFloat(service.folders.count + 1) * rowHeight, 272))
            Divider()
            Row(icon: "sparkles", title: CleanupText.reviewAndFreeSpace.text(), subtitle: tx("Only opens a list; deletes nothing", "Solo abre una lista; no borra nada")) {
                (NSApp.delegate as? AppDelegate)?.tray.flyout?.hide()
                CleanupWindowController.shared.show()
            }
            Row(icon: "arrow.clockwise", title: tx("Measure again", "Volver a medir")) { service.refresh(extra: store.config.diskFolders, force: true) }
            LinkRow(title: tx("Storage settings…", "Ajustes de almacenamiento…"), pane: "com.apple.settings.Storage")
        }
        // Opened from the bar or from More ⌃ (which sets the kind directly): both measure here. A fresh list is kept.
        .onAppear { service.refresh(extra: store.config.diskFolders) }
    }

    private func legend(_ c: Color, _ title: String, _ bytes: Int64) -> some View {
        HStack(spacing: 4) {
            Circle().fill(c).frame(width: 7, height: 7)
            Text("\(title) \(diskBytes(bytes))").font(.system(size: 10.5)).flyoutSecondary()
        }
    }

    private func folderRow(_ f: DiskFolder, top: Double) -> some View {
        Button { if !f.path.isEmpty { NSWorkspace.shared.open(URL(fileURLWithPath: f.path)) } } label: {
            HStack(spacing: 10) {
                Image(systemName: f.symbol).frame(width: 18).flyoutSecondary()
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(f.name).font(.system(size: 12.5)).lineLimit(1)
                        Spacer(minLength: 6)
                        if let b = f.bytes {
                            Text((f.partial ? "≥ " : "") + diskBytes(b)).font(.system(size: 11.5)).monospacedDigit().flyoutSecondary()
                        } else {
                            SystemLoadingPulse { SystemSkeletonMark().frame(width: 44, height: 10) }
                        }
                    }
                    GeometryReader { g in
                        Capsule().fill(Color.primary.opacity(0.1))
                            .overlay(alignment: .leading) {
                                if f.bytes != nil {
                                    Capsule().fill(accent.opacity(0.75)).frame(width: g.size.width * CGFloat(Double(f.bytes ?? 0) / top))
                                }
                            }
                    }.frame(height: 3)
                }
            }
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
        .help(f.path.isEmpty ? tx("macOS, system data, the Trash and anything not in the list", "macOS, datos del sistema, la Papelera y lo que no está en la lista") : f.partial ? f.path + tx(" — some files can't be read; the real size is larger", " — hay archivos sin permiso de lectura; el tamaño real es mayor") : f.path)
    }
}

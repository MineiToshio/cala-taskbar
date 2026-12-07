import AppKit
import CryptoKit
import Foundation

/// Vercel project avatars, kept as one normalized 64×64 PNG per project under Caches/<bundle id>/ProjectIcons.
///
/// It reads no token and calls nothing but Vercel's public avatar route. The project list reads (Vercel tab and the
/// background refresh) feed it links; views only read what is already in memory and never start a fetch.
@MainActor
final class ProjectIconStore: ObservableObject {
    static let shared = ProjectIconStore()
    /// Tests and the snapshot harness point the store away from the real Caches folder.
    static var directoryOverride: URL?

    struct Icon {
        let image: NSImage
        let traits: ProjectIconCore.Traits
    }

    @Published private(set) var revision = 0

    private struct Entry: Codable {
        var avatar: String
        var file: String?
        var traits: ProjectIconCore.Traits?
        var failures = 0
        var retryAt: Date?
    }

    private struct Index: Codable {
        var links: [String: ProjectIconCore.Link] = [:]
        var entries: [String: Entry] = [:]
    }

    private nonisolated static let side = 64
    private nonisolated static let maxEntries = 400
    private nonisolated static let maxBytes = 256 * 1024
    private nonisolated static let maxConcurrent = 2
    private nonisolated static let imageTypes: Set<String> = ["image/png", "image/svg+xml", "image/jpeg", "image/webp", "image/x-icon"]

    private var links: [String: ProjectIconCore.Link] = [:]
    private var entries: [String: Entry] = [:]
    private var icons: [String: Icon] = [:]
    private var started = false
    private var preloaded = false
    /// Links arrived or were cleared after start(): the stored links must not replace them.
    private var linksTouched = false
    /// Goes up whenever links are cleared, so a fetch that began before cannot apply.
    private var generation = 0
    private var tasks: [String: Task<Void, Never>] = [:]
    /// After a transient error (offline, timeout): in memory only, so the next attempt waits instead of looping.
    private var pausedUntil: [String: Date] = [:]
    private var preloadTask: Task<Void, Never>?
    private var session: URLSession?
    private let disk = DispatchQueue(label: "cala.project-icons.disk", qos: .utility)

    private init() {}

    // MARK: Reading (views)

    func mark(projectID: String) -> Icon? {
        guard let avatar = links[projectID]?.avatar, entries[projectID]?.avatar == avatar else { return nil }
        return icons[projectID]
    }

    func mark(forKey key: String) -> Icon? {
        ProjectIconCore.linkedProject(forKey: key, links: links).flatMap { mark(projectID: $0.projectID) }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        linksTouched = false
        session = Self.makeSession()
        guard !preloaded else {
            scheduleFetches()
            return
        }
        let folder = Self.directory
        preloadTask = Task { [weak self] in
            let stored = await Task.detached(priority: .utility) { Self.readStore(folder) }.value
            self?.finishPreload(stored)
        }
    }

    func stop() {
        started = false
        // A fetch of the old session must not apply, nor clear a later fetch's slot.
        generation += 1
        preloadTask?.cancel()
        preloadTask = nil
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: Inputs (list reads)

    /// One list read's projects. `completeTeams` names the teams read in full ("" for links without a team).
    func update(links update: [ProjectIconCore.Link], completeTeams: Set<String>) {
        guard started else { return }
        linksTouched = true
        let merged = ProjectIconCore.merge(links, update: update, completeTeams: completeTeams)
        guard merged != links else {
            scheduleFetches()
            return
        }
        links = merged
        reconcileEntries()
        revision += 1
        persist()
        scheduleFetches()
    }

    /// Forgets which projects exist (a new token, or an account that is gone). Stored images stay on disk.
    func clearLinks() {
        generation += 1
        linksTouched = true
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        guard !links.isEmpty else { return }
        links.removeAll()
        revision += 1
        if started { persist() }
    }

    /// Drops what no longer matches its link: a removed avatar loses its icon, a changed one is due again.
    private func reconcileEntries() {
        for (id, entry) in entries {
            guard let link = links[id] else { continue }
            if link.avatar != entry.avatar {
                entries[id] = nil
                icons[id] = nil
            }
        }
    }

    private func finishPreload(_ stored: (index: Index, images: [String: Data])?) {
        preloadTask = nil
        preloaded = true
        if let stored {
            if !linksTouched { links = stored.index.links }
            for (id, entry) in stored.index.entries where entries[id] == nil {
                entries[id] = entry
                if let file = entry.file, let data = stored.images[file], let traits = entry.traits,
                   let image = NSImage(data: data) {
                    icons[id] = Icon(image: image, traits: traits)
                }
            }
            reconcileEntries()
            revision += 1
        }
        guard started else { return }
        scheduleFetches()
    }

    // MARK: Fetching

    private func isDue(_ link: ProjectIconCore.Link, now: Date) -> Bool {
        guard let avatar = link.avatar, ProjectIconCore.avatarURL(link) != nil else { return false }
        guard (pausedUntil[link.projectID] ?? .distantPast) <= now else { return false }
        guard let entry = entries[link.projectID], entry.avatar == avatar else { return true }
        // A stored image that could not be read back is fetched again.
        if entry.file != nil { return icons[link.projectID] == nil }
        return (entry.retryAt ?? .distantPast) <= now
    }

    private func scheduleFetches() {
        guard started, preloaded, let session else { return }
        let now = Date()
        for link in links.values.sorted(by: { $0.projectID < $1.projectID }) {
            guard tasks.count < Self.maxConcurrent else { return }
            guard tasks[link.projectID] == nil, isDue(link, now: now), let avatar = link.avatar,
                  let url = ProjectIconCore.avatarURL(link) else { continue }
            let id = link.projectID
            let generation = generation
            tasks[id] = Task { [weak self] in
                let result = await Self.fetch(url, session: session)
                self?.finish(id, avatar: avatar, generation: generation, result: result)
            }
        }
    }

    private enum Fetched: Sendable {
        case ok(png: Data, traits: ProjectIconCore.Traits)
        case outcome(ProjectIconCore.Outcome)
    }

    private func finish(_ id: String, avatar: String, generation: Int, result: Fetched) {
        guard generation == self.generation else { return }
        tasks[id] = nil
        defer { scheduleFetches() }
        guard started, ProjectIconCore.shouldApply(fetched: (id, avatar, generation), current: links,
                                                   generation: self.generation) else { return }
        switch result {
        case .ok(let png, let traits):
            guard let image = NSImage(data: png) else { return }
            let file = Self.fileName(projectID: id, avatar: avatar)
            entries[id] = Entry(avatar: avatar, file: file, traits: traits)
            icons[id] = Icon(image: image, traits: traits)
            let folder = Self.directory
            disk.async { Self.write(png, named: file, in: folder) }
            revision += 1
        case .outcome(.transient), .outcome(.ok):
            pausedUntil[id] = Date().addingTimeInterval(300)
            return
        case .outcome(.rejected), .outcome(.failed):
            let failures = (entries[id]?.avatar == avatar ? entries[id]?.failures ?? 0 : 0) + 1
            entries[id] = Entry(avatar: avatar, file: nil, traits: nil, failures: failures,
                                retryAt: Date().addingTimeInterval(ProjectIconCore.retryDelay(failures: failures)))
            icons[id] = nil
        }
        persist()
    }

    private nonisolated static func fetch(_ url: URL, session: URLSession) async -> Fetched {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Cala/\(Telemetry.appVersion())", forHTTPHeaderField: "User-Agent")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let type = http.mimeType?.lowercased(), imageTypes.contains(type),
                  http.expectedContentLength <= Int64(maxBytes) else {
                bytes.task.cancel()
                return .outcome(.failed)
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes {
                    bytes.task.cancel()
                    return .outcome(.failed)
                }
            }
            guard !ProjectIconCore.isVercelPlaceholder(data), let image = NSImage(data: data),
                  let normalized = normalize(image) else { return .outcome(.rejected) }
            return .ok(png: normalized.png, traits: normalized.traits)
        } catch {
            switch (error as? URLError)?.code {
            case .notConnectedToInternet?, .networkConnectionLost?, .timedOut?, .cancelled?: return .outcome(.transient)
            default: return .outcome(.failed)
            }
        }
    }

    /// Draws the image aspect-fit into a 64×64 RGBA bitmap and measures it. nil when it draws (almost) nothing.
    nonisolated static func normalize(_ image: NSImage) -> (png: Data, traits: ProjectIconCore.Traits)? {
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        let largest = bitmaps.max { $0.pixelsWide < $1.pixelsWide }
        let sourcePixels = largest?.pixelsWide ?? side
        let width = Double(largest?.pixelsWide ?? Int(image.size.width))
        let height = Double(largest?.pixelsHigh ?? Int(image.size.height))
        guard width > 0, height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: side * 4, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let scale = Double(side) / max(width, height)
        let target = NSRect(x: (Double(side) - width * scale) / 2, y: (Double(side) - height * scale) / 2,
                            width: width * scale, height: height * scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        // Small bitmaps scale by whole steps without blur; everything else is resampled smoothly.
        let crisp = largest != nil && sourcePixels < side && side % sourcePixels == 0 && width == height
        context.imageInterpolation = crisp ? .none : .high
        context.cgContext.clear(CGRect(x: 0, y: 0, width: side, height: side))
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                   hints: [.interpolation: NSNumber(value: (crisp ? NSImageInterpolation.none : .high).rawValue)])
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        guard let pixels = rep.bitmapData else { return nil }
        let rgba = Array(UnsafeBufferPointer(start: pixels, count: side * side * 4))
        let traits = ProjectIconCore.traits(rgba: rgba, side: side, sourcePixels: sourcePixels)
        guard ProjectIconCore.isUsable(traits), let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, traits)
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = maxConcurrent
        return URLSession(configuration: configuration, delegate: SessionGuard(), delegateQueue: nil)
    }

    /// Follows only same-host https redirects, and answers no credential challenge.
    private final class SessionGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let host = task.originalRequest?.url?.host?.lowercased()
            let allowed = request.url?.scheme?.lowercased() == "https" && host != nil
                && request.url?.host?.lowercased() == host
            completionHandler(allowed ? request : nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    // MARK: Disk

    private static var directory: URL? {
        if let directoryOverride { return directoryOverride }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.cala", isDirectory: true)
            .appendingPathComponent("ProjectIcons", isDirectory: true)
    }

    private static func fileName(projectID: String, avatar: String) -> String {
        SHA256.hash(data: Data((projectID + "|" + avatar).utf8)).map { String(format: "%02x", $0) }.joined() + ".png"
    }

    private func persist() {
        var kept = entries
        if kept.count > Self.maxEntries {
            // Projects that still exist go first, then the rest by id.
            let order = kept.keys.sorted { (links[$0] == nil ? 1 : 0, $0) < (links[$1] == nil ? 1 : 0, $1) }
            for id in order.dropFirst(Self.maxEntries) {
                kept[id] = nil
                icons[id] = nil
            }
            entries = kept
        }
        let index = Index(links: links, entries: kept)
        let folder = Self.directory
        disk.async { Self.writeIndex(index, in: folder) }
    }

    private nonisolated static func lstatMode(_ url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    /// The folder, created 0700, or nil when it is anything but a real directory (a symlink included).
    private nonisolated static func privateFolder(_ folder: URL?, create: Bool) -> URL? {
        guard let folder else { return nil }
        if create, lstatMode(folder) == nil {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = folder
            try? excluded.setResourceValues(values)
        }
        guard lstatMode(folder) == S_IFDIR else { return nil }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        return folder
    }

    /// Reads a regular file only; a symlink is never followed.
    private nonisolated static func readFile(_ url: URL, limit: Int) -> Data? {
        guard lstatMode(url) == S_IFREG else { return nil }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    /// Atomic: a 0600 temporary file renamed over the target (rename replaces a symlink, never follows it).
    private nonisolated static func writeAtomically(_ data: Data, to url: URL) -> Bool {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return true
    }

    private nonisolated static func write(_ png: Data, named name: String, in folder: URL?) {
        guard let folder = privateFolder(folder, create: true) else { return }
        _ = writeAtomically(png, to: folder.appendingPathComponent(name))
    }

    private nonisolated static func writeIndex(_ index: Index, in folder: URL?) {
        guard let folder = privateFolder(folder, create: true), let data = try? JSONEncoder().encode(index),
              writeAtomically(data, to: folder.appendingPathComponent("index.json")) else { return }
        // Images the index no longer names go away.
        let referenced = Set(index.entries.values.compactMap(\.file))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".png") && !referenced.contains(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private nonisolated static func readStore(_ folder: URL?) -> (index: Index, images: [String: Data])? {
        guard let folder = privateFolder(folder, create: false),
              let data = readFile(folder.appendingPathComponent("index.json"), limit: 4 * 1024 * 1024),
              let index = try? JSONDecoder().decode(Index.self, from: data) else { return nil }
        var images: [String: Data] = [:]
        for name in Set(index.entries.values.compactMap(\.file)).prefix(maxEntries)
        where name.hasSuffix(".png") && !name.contains("/") {
            images[name] = readFile(folder.appendingPathComponent(name), limit: maxBytes)
        }
        return (index, images)
    }
}

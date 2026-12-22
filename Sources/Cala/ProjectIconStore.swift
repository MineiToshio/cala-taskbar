import AppKit
import CryptoKit
import Foundation
import ImageIO

/// Vercel project avatars, kept as one normalized 64×64 PNG per project under Caches/<bundle id>/ProjectIcons.
///
/// It reads no token and calls nothing but Vercel's public avatar route. The project list reads (Vercel tab and the
/// background refresh) feed it links; views only read what is already in memory and never start a fetch.
/// Every disk access runs in order on one serial queue, and nothing is written before the stored index was read.
@MainActor
final class ProjectIconStore: ObservableObject {
    static let shared = ProjectIconStore()
    /// The snapshot harness points the shared store away from the real Caches folder.
    static var directoryOverride: URL?

    struct Icon {
        let image: NSImage
        let traits: ProjectIconCore.Traits
    }

    /// What one fetch produced. Internal so offline checks can stand in for the network.
    enum Fetched: Sendable {
        case body(Data)
        case ok(png: Data, traits: ProjectIconCore.Traits)
        case outcome(ProjectIconCore.Outcome)
    }

    typealias Fetch = @Sendable (URL) async -> Fetched

    @Published private(set) var revision = 0

    private struct Entry: Codable, Sendable {
        var avatar: String
        var file: String?
        var traits: ProjectIconCore.Traits?
        var failures = 0
        var retryAt: Date?
        /// Not a usable logo (a placeholder, blank or undecodable): never fetched again for this avatar value.
        var rejected = false
    }

    private struct Index: Codable, Sendable {
        var links: [String: ProjectIconCore.Link] = [:]
        var entries: [String: Entry] = [:]
    }

    private nonisolated static let side = 64
    private nonisolated static let maxEntries = 400
    private nonisolated static let maxBytes = 256 * 1024
    private nonisolated static let maxConcurrent = 2
    private nonisolated static let maxPixels = 4096
    private nonisolated static let imageTypes: Set<String> = [
        "image/png", "image/svg+xml", "image/jpeg", "image/webp", "image/x-icon", "image/vnd.microsoft.icon", "image/gif"
    ]

    private let fixedDirectory: URL?
    private let injectedFetch: Fetch?
    private var links: [String: ProjectIconCore.Link] = [:]
    private var fetchLinks: [(ProjectIconCore.Link, URL)] = []
    private var linkIndex = ProjectIconCore.LinkIndex()
    private var entries: [String: Entry] = [:]
    private var icons: [String: Icon] = [:]
    private var started = false
    private var preloaded = false
    /// Links arrived or were cleared before the stored index was read: they are merged over the stored links.
    private var linksTouched = false
    /// A clear made before preload wins over the stored links, even across a stop and restart.
    private var clearedBeforePreload = false
    /// Goes up whenever links are cleared or the store stops, so an older fetch cannot apply.
    private var generation = 0
    private var tasks: [String: Task<Void, Never>] = [:]
    /// After a transient error (offline, timeout): in memory only, so the next attempt waits instead of looping.
    private var pausedUntil: [String: Date] = [:]
    private var cacheGeneration = 0
    private var preloadTask: Task<Void, Never>?
    private var session: URLSession?
    private let disk = DispatchQueue(label: "cala.project-icons.disk", qos: .utility)

    /// `directory` and `fetch` are for offline checks; the app uses `shared`.
    init(directory: URL? = nil, fetch: Fetch? = nil) {
        fixedDirectory = directory
        injectedFetch = fetch
    }

    private var directory: URL? {
        if let fixedDirectory { return fixedDirectory }
        if let override = Self.directoryOverride { return override }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.cala", isDirectory: true)
            .appendingPathComponent("ProjectIcons", isDirectory: true)
    }

    // MARK: Reading (views)

    func mark(projectID: String) -> Icon? {
        guard let avatar = links[projectID]?.avatar, entries[projectID]?.avatar == avatar else { return nil }
        return icons[projectID]
    }

    /// A repo id ("org/repo") or, only when no project shares it, a project name.
    func mark(forKey key: String) -> Icon? {
        linkIndex.project(forKey: key).flatMap { mark(projectID: $0.projectID) }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        if injectedFetch == nil { session = Self.makeSession() }
        guard !preloaded else {
            scheduleFetches()
            return
        }
        guard preloadTask == nil else { return }
        let folder = directory
        let disk = disk
        let cacheGeneration = cacheGeneration
        preloadTask = Task { [weak self] in
            let stored = await withCheckedContinuation { continuation in
                disk.async { continuation.resume(returning: Self.readStore(folder)) }
            }
            self?.finishPreload(stored, generation: cacheGeneration)
        }
    }

    func stop() {
        started = false
        generation += 1
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        session?.invalidateAndCancel()
        session = nil
        cacheGeneration += 1
        preloadTask?.cancel()
        preloadTask = nil
        setLinks([:])
        entries.removeAll()
        icons.removeAll()
        pausedUntil.removeAll()
        preloaded = false
        linksTouched = false
    }

    // MARK: Inputs (list reads)

    /// One list read's projects. `completeTeams` names the teams read in full ("" for links without a team);
    /// `knownTeams`, when the read had the full teams list, is every team of the account.
    func update(links update: [ProjectIconCore.Link], completeTeams: Set<String>, knownTeams: Set<String>? = nil) {
        guard started else { return }
        linksTouched = true
        let merged = ProjectIconCore.merge(links, update: update, completeTeams: completeTeams, knownTeams: knownTeams)
        guard merged != links else {
            scheduleFetches()
            return
        }
        setLinks(merged)
        reconcileEntries()
        revision += 1
        persist()
        scheduleFetches()
    }

    /// Forgets which projects exist (a new token, or no token). Stored images stay on disk. Runs whether or not
    /// the store is started, and the stored index forgets them too.
    func clearLinks() {
        generation += 1
        linksTouched = true
        if !preloaded { clearedBeforePreload = true }
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        let had = !links.isEmpty
        setLinks([:])
        if had { revision += 1 }
        if preloaded {
            if had { persist() }
        } else {
            // The index was not read yet: clear its links on disk, in order before any later read.
            let folder = directory
            disk.async { Self.clearStoredLinks(in: folder) }
        }
    }

    private func setLinks(_ value: [String: ProjectIconCore.Link]) {
        links = value
        linkIndex = ProjectIconCore.LinkIndex(value)
        fetchLinks = Array(value.values.sorted { $0.projectID < $1.projectID }.lazy.compactMap { link in
            ProjectIconCore.avatarURL(link).map { (link, $0) }
        }.prefix(Self.maxEntries))
    }

    /// Drops what no longer matches its link: a removed avatar loses its icon, a changed one is due again.
    private func reconcileEntries() {
        for (id, entry) in entries {
            guard let link = links[id], link.avatar != entry.avatar else { continue }
            entries[id] = nil
            icons[id] = nil
            pausedUntil[id] = nil
        }
    }

    private func finishPreload(_ stored: Index?, generation: Int) {
        guard generation == cacheGeneration else { return }
        defer { clearedBeforePreload = false }
        preloadTask = nil
        preloaded = true
        if let stored {
            // What arrived meanwhile wins field by field; a clear meanwhile drops the stored links.
            let base = clearedBeforePreload ? [:] : stored.links
            setLinks(ProjectIconCore.merge(base, update: Array(links.values), completeTeams: []))
            for (id, entry) in stored.entries where entries[id] == nil {
                entries[id] = entry
            }
            reconcileEntries()
            let folder = directory
            let wanted = entries.compactMap { id, entry in entry.file.map { (id, $0) } }
            // Images load off the main actor; the index alone is enough to start.
            Task { [weak self] in
                let disk = self?.disk
                let images: [String: Data] = await withCheckedContinuation { continuation in
                    guard let disk else { return continuation.resume(returning: [:]) }
                    disk.async { continuation.resume(returning: Self.readImages(wanted, in: folder)) }
                }
                self?.finishImages(images, wanted: wanted, generation: generation)
            }
        }
        if linksTouched { persist() }
        revision += 1
        scheduleFetches()
    }

    private func finishImages(_ images: [String: Data], wanted: [(String, String)], generation: Int) {
        guard generation == cacheGeneration else { return }
        for (id, file) in wanted where icons[id] == nil && entries[id]?.file == file {
            if let data = images[id], let traits = entries[id]?.traits, let image = NSImage(data: data) {
                icons[id] = Icon(image: image, traits: traits)
            } else if entries[id]?.file != nil {
                // Missing or unreadable on disk: fetched again.
                entries[id]?.file = nil
                entries[id]?.traits = nil
            }
        }
        revision += 1
        scheduleFetches()
    }

    // MARK: Fetching

    private func isDue(_ link: ProjectIconCore.Link, now: Date) -> Bool {
        guard let avatar = link.avatar else { return false }
        guard (pausedUntil[link.projectID] ?? .distantPast) <= now else { return false }
        guard let entry = entries[link.projectID], entry.avatar == avatar else { return true }
        if entry.rejected { return false }
        // A stored image is fetched again only once it is known to be unreadable.
        if entry.file != nil { return false }
        return (entry.retryAt ?? .distantPast) <= now
    }

    private func scheduleFetches() {
        guard started, preloaded else { return }
        let fetch: Fetch
        if let injectedFetch {
            fetch = injectedFetch
        } else if let session {
            fetch = { url in await Self.fetch(url, session: session) }
        } else {
            return
        }
        let now = Date()
        for (link, url) in fetchLinks {
            guard tasks.count < Self.maxConcurrent else { return }
            guard tasks[link.projectID] == nil, isDue(link, now: now), let avatar = link.avatar else { continue }
            let id = link.projectID
            let generation = generation
            tasks[id] = Task { [weak self] in
                var result = await fetch(url)
                if case .body(let data) = result {
                    guard await self?.recordDecodeAttempt(id, avatar: avatar, generation: generation) == true else {
                        self?.finish(id, avatar: avatar, generation: generation, result: .outcome(.transient))
                        return
                    }
                    result = await Self.decode(data)
                }
                self?.finish(id, avatar: avatar, generation: generation, result: result)
            }
        }
    }

    private func recordDecodeAttempt(_ id: String, avatar: String, generation: Int) async -> Bool {
        guard started, ProjectIconCore.shouldApply(fetched: (id, avatar, generation), current: links,
                                                   generation: self.generation) else { return false }
        let failures = (entries[id]?.failures ?? 0) + 1
        entries[id] = Entry(avatar: avatar, failures: failures,
                            retryAt: Date().addingTimeInterval(ProjectIconCore.retryDelay(failures: failures)))
        persist()
        await drainDisk()
        return !Task.isCancelled && ProjectIconCore.shouldApply(fetched: (id, avatar, generation), current: links,
                                                                 generation: self.generation)
    }

    private func finish(_ id: String, avatar: String, generation: Int, result: Fetched) {
        guard generation == self.generation else { return }
        tasks[id] = nil
        defer { scheduleFetches() }
        guard started, ProjectIconCore.shouldApply(fetched: (id, avatar, generation), current: links,
                                                   generation: self.generation) else { return }
        let previous = entries[id]?.avatar == avatar ? entries[id] : nil
        switch result {
        case .ok(let png, let traits):
            guard let image = NSImage(data: png) else { return }
            let file = Self.fileName(projectID: id, avatar: avatar)
            entries[id] = Entry(avatar: avatar, file: file, traits: traits)
            icons[id] = Icon(image: image, traits: traits)
            let folder = directory
            disk.async { Self.write(png, named: file, in: folder) }
            revision += 1
        case .body, .outcome(.transient), .outcome(.ok):
            pausedUntil[id] = Date().addingTimeInterval(300)
            return
        case .outcome(.rejected):
            entries[id] = Entry(avatar: avatar, rejected: true)
            icons[id] = nil
        case .outcome(.failed):
            let failures = (previous?.failures ?? 0) + 1
            entries[id] = Entry(avatar: avatar, failures: failures,
                                retryAt: Date().addingTimeInterval(ProjectIconCore.retryDelay(failures: failures)))
            icons[id] = nil
        }
        persist()
    }

    private nonisolated static func fetch(_ url: URL, session: URLSession) async -> Fetched {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        request.setValue("Cala/\(version)", forHTTPHeaderField: "User-Agent")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let load = Load(limit: maxBytes, types: imageTypes)
        let result = await load.run(request, session: session)
        switch result {
        case .failed: return .outcome(.failed)
        case .transient: return .outcome(.transient)
        case .body(let data): return .body(data)
        }
    }

    private nonisolated static func decode(_ data: Data) async -> Fetched {
        guard let normalized = normalize(data) else { return .outcome(.rejected) }
        return .ok(png: normalized.png, traits: normalized.traits)
    }

    /// The longest side of a bitmap file's largest image, read without decoding it (`Int.max` when it can't be
    /// read); nil when the data is no bitmap.
    private nonisolated static func bitmapSide(_ data: Data) -> Int? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif", "com.microsoft.ico", "org.webmproject.webp"].contains(type)
        else { return nil }
        var side = 0
        for index in 0..<CGImageSourceGetCount(source) {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int, height > 0 else { return .max }
            side = max(side, width, height)
        }
        return side
    }

    nonisolated static func normalize(_ data: Data) -> (png: Data, traits: ProjectIconCore.Traits)? {
        guard !ProjectIconCore.isVercelPlaceholder(data) else { return nil }
        if let side = bitmapSide(data) {
            guard side <= maxPixels else { return nil }
        } else {
            guard ProjectIconCore.hasBoundedSVGExpansion(data, bitmapCost: { embedded in
                bitmapSide(embedded).map { $0 <= maxPixels ? $0 * $0 / (side * side) : .max }
            }) else { return nil }
        }
        return NSImage(data: data).flatMap(normalize)
    }

    /// One request read in chunks: it stops as soon as the status, type or size is wrong. Follows only same-host
    /// https redirects and answers no credential challenge.
    private final class Load: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        enum Result: Sendable { case body(Data), failed, transient }

        private let limit: Int
        private let types: Set<String>
        private let lock = NSLock()
        private var data = Data()
        private var refused = false
        private var continuation: CheckedContinuation<Result, Never>?

        init(limit: Int, types: Set<String>) {
            self.limit = limit
            self.types = types
        }

        func run(_ request: URLRequest, session: URLSession) async -> Result {
            let task = session.dataTask(with: request)
            task.delegate = self
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.withLock { self.continuation = continuation }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let type = http.mimeType?.lowercased(), types.contains(type),
                  http.expectedContentLength <= Int64(limit) else {
                lock.withLock { refused = true }
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            let tooBig = lock.withLock { () -> Bool in
                data.append(chunk)
                if data.count > limit { refused = true }
                return refused
            }
            if tooBig { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (continuation, result) = lock.withLock { () -> (CheckedContinuation<Result, Never>?, Result) in
                let pending = self.continuation
                self.continuation = nil
                if refused { return (pending, .failed) }
                if let code = (error as? URLError)?.code {
                    switch code {
                    case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cancelled: return (pending, .transient)
                    default: return (pending, .failed)
                    }
                }
                return (pending, error == nil ? .body(data) : .failed)
            }
            continuation?.resume(returning: result)
        }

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

    /// Draws the image aspect-fit into a 64×64 RGBA bitmap and measures it. nil when it draws (almost) nothing.
    nonisolated static func normalize(_ image: NSImage) -> (png: Data, traits: ProjectIconCore.Traits)? {
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        let largest = bitmaps.max { $0.pixelsWide < $1.pixelsWide }
        let sourcePixels = largest?.pixelsWide ?? side
        let width = largest.map { Double($0.pixelsWide) } ?? Double(image.size.width).rounded(.down)
        let height = largest.map { Double($0.pixelsHigh) } ?? Double(image.size.height).rounded(.down)
        guard width.isFinite, height.isFinite, width > 0, height > 0, width <= 100_000, height <= 100_000,
              bitmaps.allSatisfy({ $0.pixelsWide <= maxPixels && $0.pixelsHigh <= maxPixels }),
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
        return URLSession(configuration: configuration)
    }

    // MARK: Disk

    private nonisolated static func fileName(projectID: String, avatar: String) -> String {
        SHA256.hash(data: Data((projectID + "|" + avatar).utf8)).map { String(format: "%02x", $0) }.joined() + ".png"
    }

    /// Writes the index. Only after the stored one was read, so an early write never drops cached images.
    private func persist() {
        guard preloaded else { return }
        if entries.count > Self.maxEntries {
            let fetching = Set(fetchLinks.map { $0.0.projectID })
            func priority(_ id: String) -> Int { fetching.contains(id) ? 0 : (links[id] != nil ? 1 : 2) }
            let order = entries.keys.sorted { (priority($0), $0) < (priority($1), $1) }
            for id in order.dropFirst(Self.maxEntries) {
                entries[id] = nil
                icons[id] = nil
            }
        }
        let index = Index(links: links, entries: entries)
        let folder = directory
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
        // Images the index no longer names go away, and so do temporary files a crash left behind (every write
        // runs on this queue, so none is in flight).
        let referenced = Set(index.entries.values.compactMap(\.file))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where (name.hasSuffix(".png") && !referenced.contains(name))
            || (name.hasPrefix(".") && name.hasSuffix(".tmp")) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private nonisolated static func readIndex(_ folder: URL?) -> Index? {
        guard let folder = privateFolder(folder, create: false),
              let data = readFile(folder.appendingPathComponent("index.json"), limit: 4 * 1024 * 1024) else { return nil }
        return try? JSONDecoder().decode(Index.self, from: data)
    }

    private nonisolated static func readStore(_ folder: URL?) -> Index? { readIndex(folder) }

    /// Clears the stored links and keeps the entries and images.
    private nonisolated static func clearStoredLinks(in folder: URL?) {
        guard var index = readIndex(folder), !index.links.isEmpty, let folder = privateFolder(folder, create: false),
              let data = try? JSONEncoder().encode({ index.links = [:]; return index }()) else { return }
        _ = writeAtomically(data, to: folder.appendingPathComponent("index.json"))
    }

    private nonisolated static func readImages(_ wanted: [(String, String)], in folder: URL?) -> [String: Data] {
        guard let folder = privateFolder(folder, create: false) else { return [:] }
        var images: [String: Data] = [:]
        for (id, name) in wanted.prefix(maxEntries) where name.hasSuffix(".png") && !name.contains("/") {
            images[id] = readFile(folder.appendingPathComponent(name), limit: maxBytes)
        }
        return images
    }

    // MARK: Offline checks

    var isPreloaded: Bool { preloaded }
    var isIdle: Bool { tasks.isEmpty && preloadTask == nil }
    var linkIDs: Set<String> { Set(links.keys) }
    func link(_ id: String) -> ProjectIconCore.Link? { links[id] }
    func isRejected(_ id: String) -> Bool { entries[id]?.rejected == true }
    func failures(_ id: String) -> Int { entries[id]?.failures ?? 0 }

    /// Waits until every disk operation queued so far is done.
    func drainDisk() async {
        let disk = disk
        await withCheckedContinuation { continuation in disk.async { continuation.resume() } }
    }
}

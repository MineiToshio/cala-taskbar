import AppKit
import Foundation

// Offline checks of ProjectIconStore: a temporary folder and a stand-in fetch, never the network or the real Caches.

func expect(_ name: String, _ condition: @autoclosure () -> Bool) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL \(name)\n".utf8))
        exit(1)
    }
    print("PASS \(name)")
}

@MainActor
func waitFor(_ name: String, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
        if Date() > deadline { expect("\(name) (timed out)", false) }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

func bitmap(_ side: Int, _ draw: () -> Void) -> NSImage {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: side * 4, bitsPerPixel: 32)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    let image = NSImage(size: NSSize(width: side, height: side))
    image.addRepresentation(rep)
    return image
}

@MainActor
func run() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cala-icons-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("ProjectIcons")
    func pngs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".png") }
    }

    let logo = bitmap(64) {
        NSColor.systemGreen.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 64, height: 64), xRadius: 14, yRadius: 14).fill()
    }
    guard let normalized = ProjectIconStore.normalize(logo) else { return expect("Store: the fixture logo normalizes", false) }
    let ok = ProjectIconStore.Fetched.ok(png: normalized.png, traits: normalized.traits)
    let link = ProjectIconCore.Link(projectID: "prj_a", teamID: "team_t", name: "cala", repoID: "fixture/cala", avatar: "a1")

    // 1. A fetched logo is stored on disk and comes back on the next launch without a fetch.
    let fetches = Counter()
    let first = ProjectIconStore(directory: folder) { _ in fetches.add(); return .body(normalized.png) }
    first.start()
    await waitFor("first preload") { first.isPreloaded }
    first.update(links: [link], completeTeams: ["team_t"])
    await waitFor("first fetch") { first.mark(projectID: "prj_a") != nil && first.isIdle }
    await first.drainDisk()
    expect("Store: a fetched logo is shown, by id and by repo", first.mark(forKey: "Fixture/Cala") != nil && fetches.count == 1)
    expect("Store: one PNG and the index are on disk",
           pngs().count == 1 && FileManager.default.fileExists(atPath: folder.appendingPathComponent("index.json").path))
    first.stop()
    expect("Store: stopping releases loaded links and images", first.linkIDs.isEmpty && first.mark(projectID: "prj_a") == nil)
    first.start()
    await waitFor("first restart") { first.mark(projectID: "prj_a") != nil }
    expect("Store: restarting the same store reuses disk", fetches.count == 1)
    first.stop()

    let stopped = ProjectIconStore(directory: folder) { _ in fetches.add(); return ok }
    stopped.start()
    stopped.stop()
    await stopped.drainDisk()
    await Task.yield()
    expect("Store: stopped preload leaves the cache empty",
           !stopped.isPreloaded && stopped.linkIDs.isEmpty && stopped.mark(projectID: "prj_a") == nil)

    let second = ProjectIconStore(directory: folder) { _ in fetches.add(); return ok }
    second.start()
    await waitFor("second launch") { second.mark(projectID: "prj_a") != nil }
    expect("Store: the next launch shows the stored logo without fetching", fetches.count == 1)
    second.stop()

    // 2. An update that arrives before the stored index was read never deletes cached images.
    let early = ProjectIconStore(directory: folder) { _ in fetches.add(); return .outcome(.failed) }
    early.start()
    early.update(links: [ProjectIconCore.Link(projectID: "prj_b", teamID: "team_t", name: "b", repoID: nil, avatar: nil)],
                 completeTeams: [])
    await waitFor("early preload") { early.isPreloaded && early.isIdle && early.mark(projectID: "prj_a") != nil }
    await early.drainDisk()
    expect("Store: an early update keeps the cached PNG and merges over the stored links",
           pngs().count == 1 && early.linkIDs == ["prj_a", "prj_b"] && early.mark(projectID: "prj_a") != nil)
    early.stop()

    // 3. A token change while stopped: the cleared links are stored, and start() does not bring them back.
    let cleared = ProjectIconStore(directory: folder) { _ in fetches.add(); return ok }
    cleared.clearLinks()
    cleared.start()
    await waitFor("cleared preload") { cleared.isPreloaded }
    await cleared.drainDisk()
    expect("Store: a clear before start wins over the stored links, and keeps the images",
           cleared.linkIDs.isEmpty && pngs().count == 1)
    cleared.stop()
    let after = ProjectIconStore(directory: folder) { _ in fetches.add(); return ok }
    after.start()
    await waitFor("after-clear preload") { after.isPreloaded }
    expect("Store: the clear was persisted", after.linkIDs.isEmpty)
    // A clear while stopped after a preload is persisted too.
    after.update(links: [link], completeTeams: [])
    await waitFor("relink") { after.mark(projectID: "prj_a") != nil }
    after.stop()
    after.clearLinks()
    await after.drainDisk()
    let reread = ProjectIconStore(directory: folder) { _ in fetches.add(); return ok }
    reread.start()
    await waitFor("reread preload") { reread.isPreloaded }
    expect("Store: a clear while stopped is persisted", reread.linkIDs.isEmpty)
    reread.stop()

    // 4. A rejected avatar is never fetched again until its value changes; a failed one backs off.
    let rejections = Counter()
    let rejecting = ProjectIconStore(directory: root.appendingPathComponent("R")) { _ in rejections.add(); return .outcome(.rejected) }
    rejecting.start()
    await waitFor("rejecting preload") { rejecting.isPreloaded }
    let blank = ProjectIconCore.Link(projectID: "prj_r", teamID: "team_t", name: "r", repoID: nil, avatar: "r1")
    rejecting.update(links: [blank], completeTeams: [])
    await waitFor("rejected") { rejecting.isRejected("prj_r") && rejecting.isIdle }
    rejecting.update(links: [ProjectIconCore.Link(projectID: "prj_r", teamID: "team_t", name: "r2", repoID: nil, avatar: "r1")],
                     completeTeams: [])
    try? await Task.sleep(nanoseconds: 50_000_000)
    expect("Store: a rejected avatar is not fetched again", rejections.count == 1 && rejecting.isIdle)
    rejecting.update(links: [ProjectIconCore.Link(projectID: "prj_r", teamID: "team_t", name: "r", repoID: nil, avatar: "r2")],
                     completeTeams: [])
    await waitFor("new avatar") { rejections.count == 2 && rejecting.isIdle }
    expect("Store: a new avatar value is fetched again", rejections.count == 2)
    rejecting.stop()

    let failures = Counter()
    let failing = ProjectIconStore(directory: root.appendingPathComponent("F")) { _ in failures.add(); return .outcome(.failed) }
    failing.start()
    await waitFor("failing preload") { failing.isPreloaded }
    let flaky = ProjectIconCore.Link(projectID: "prj_f", teamID: "team_t", name: "f", repoID: nil, avatar: "f1")
    failing.update(links: [flaky], completeTeams: [])
    await waitFor("failed") { failing.failures("prj_f") == 1 && failing.isIdle }
    failing.update(links: [flaky, ProjectIconCore.Link(projectID: "prj_g", teamID: "team_t", name: "g", repoID: nil, avatar: nil)],
                   completeTeams: [])
    try? await Task.sleep(nanoseconds: 50_000_000)
    expect("Store: a failed fetch waits for its retry time", failures.count == 1 && !failing.isRejected("prj_f"))
    failing.stop()

    // 5. SVGs through the real normalization: a <mask> logo that draws nothing is rejected, a plain one is kept.
    let masked = """
    <svg width="48" height="48" fill="none" xmlns="http://www.w3.org/2000/svg"><mask id="m" style="mask-type:alpha" \
    maskUnits="userSpaceOnUse" x="0" y="0" width="48" height="48"><circle cx="24" cy="24" r="24" fill="#000"/></mask>\
    <g mask="url(#m)"><circle cx="24" cy="24" r="23" fill="#000"/><rect x="30" y="14" width="3" height="19" fill="#fff"/></g></svg>
    """
    let plain = ##"<svg width="48" height="48" xmlns="http://www.w3.org/2000/svg"><circle cx="24" cy="24" r="20" fill="#0070f3"/></svg>"##
    let maskedImage = NSImage(data: Data(masked.utf8))
    expect("Store: an inline <mask> SVG decodes but is rejected as blank",
           maskedImage != nil && maskedImage.flatMap(ProjectIconStore.normalize) == nil)
    expect("Store: a plain SVG logo is kept", NSImage(data: Data(plain.utf8)).flatMap(ProjectIconStore.normalize) != nil)
    let large = plain.replacingOccurrences(of: #"width="48" height="48""#,
                                           with: #"width="120000" height="120000" viewBox="0 0 48 48""#)
    expect("Store: an oversized SVG is rejected", NSImage(data: Data(large.utf8)).flatMap(ProjectIconStore.normalize) == nil)
    let referenced = ##"<svg width="48" height="48" xmlns="http://www.w3.org/2000/svg"><defs><circle id="logo" cx="24" cy="24" r="20" fill="#0070f3"/></defs><use href="#logo"/></svg>"##
    expect("Store: a small SVG with a reference is accepted", ProjectIconCore.hasBoundedSVGExpansion(Data(referenced.utf8)))
    let repeatedID = ##"<svg width="48" height="48" xmlns="http://www.w3.org/2000/svg"><defs><circle id="logo" cx="24" cy="24" r="20" fill="#0070f3"/></defs><g id="logo"/><use href="#logo"/></svg>"##
    expect("Store: a logo that repeats an id is kept", ProjectIconStore.normalize(Data(repeatedID.utf8)) != nil)
    let looped = ##"<svg xmlns="http://www.w3.org/2000/svg"><g id="a"><use href="#b"/></g><g id="b"/><g id="b"><use href="#a"/></g></svg>"##
    expect("Store: an SVG whose references loop is rejected", !ProjectIconCore.hasBoundedSVGExpansion(Data(looped.utf8)))
    let nested = "<svg><g id=\"n0\"/>" + (1...6).map { level in
        "<g id=\"n\(level)\">" + String(repeating: "<use href=\"#n\(level - 1)\"/>", count: 10) + "</g>"
    }.joined() + "</svg>"
    expect("Store: an SVG that expands past the budget is rejected", !ProjectIconCore.hasBoundedSVGExpansion(Data(nested.utf8)))
    func maskChain(_ paint: (Int) -> String, style: String = "") -> Data {
        Data(("<svg>\(style)<mask id=\"m0\"><rect/></mask>" + (1...6).map { level in
            "<mask id=\"m\(level)\">" + String(repeating: "<rect \(paint(level - 1))/>", count: 10) + "</mask>"
        }.joined() + "<rect \(paint(6))/></svg>").utf8)
    }
    let sheet = "<style>" + (0...6).map { ".c\($0){mask:url(#m\($0))}" }.joined() + "</style>"
    expect("Store: masks count wherever they are applied, by attribute or style sheet",
           !ProjectIconCore.hasBoundedSVGExpansion(maskChain { "mask=\"url(#m\($0))\"" })
           && !ProjectIconCore.hasBoundedSVGExpansion(maskChain({ "class=\"c\($0)\"" }, style: sheet))
           && ProjectIconCore.hasBoundedSVGExpansion(maskChain { _ in "mask=\"url(#m0)\"" }))
    func embedding(_ data: Data) -> Data {
        Data(##"<svg width="48" height="48" xmlns="http://www.w3.org/2000/svg"><image width="48" height="48" href="data:;base64,\##(data.base64EncodedString())"/></svg>"##.utf8)
    }
    expect("Store: an SVG logo with an embedded image is kept, and one with an unbounded image is rejected",
           ProjectIconStore.normalize(embedding(normalized.png)) != nil
           && ProjectIconStore.normalize(embedding(Data(looped.utf8))) == nil)
    let manyShapes = "<svg>" + String(repeating: "<circle/>", count: 4096) + "</svg>"
    expect("Store: an SVG beyond the element budget is rejected", !ProjectIconCore.hasBoundedSVGExpansion(Data(manyShapes.utf8)))
    expect("Store: a normal PNG passes the input check", ProjectIconStore.normalize(normalized.png) != nil)

    // 6. A full cache limits the fetch queue, including rejected and failed logos.
    let bulkCount = Counter()
    let bulk = ProjectIconStore(directory: root.appendingPathComponent("Bulk")) { url in
        bulkCount.add()
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "projectId" }?.value
        if bulkCount.count > 401 { return .outcome(.transient) }
        switch Int(id?.suffix(3) ?? "") ?? 0 {
        case let n where n % 3 == 0: return ok
        case let n where n % 3 == 1: return .outcome(.rejected)
        default: return .outcome(.failed)
        }
    }
    let manyLinks = (0...400).map {
        ProjectIconCore.Link(projectID: String(format: "prj_%03d", $0), teamID: "team_t",
                             name: nil, repoID: nil, avatar: "logo")
    }
    bulk.start()
    await waitFor("bulk preload") { bulk.isPreloaded }
    bulk.update(links: manyLinks, completeTeams: ["team_t"])
    await waitFor("bulk fetches") { bulk.isIdle }
    expect("Store: at most 400 linked avatars are fetched", bulkCount.count == 400)
    bulk.update(links: Array(manyLinks.dropFirst()), completeTeams: ["team_t"])
    await waitFor("replacement fetch") { bulk.isIdle }
    expect("Store: one replacement is fetched when a slot is freed", bulkCount.count == 401)
    bulk.stop()
    await bulk.drainDisk()

}

await run()
print("project icon store checks passed")

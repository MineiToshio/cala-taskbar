import AppKit
import SwiftUI

@MainActor
final class StartupWindowController: NSObject, NSWindowDelegate {
    static let shared = StartupWindowController()
    static let minimumContentSize = CGSize(width: 720, height: 480)
    private var window: NSWindow?
    private var visibility = StartupWindowVisibility()

    func show() {
        let store = StartupItemsStore.shared
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 660),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: StartupWindowView(store: store))
            host.sizingOptions = []
            window.contentView = host
            window.contentMinSize = Self.minimumContentSize
            window.delegate = self
            window.center()
            self.window = window
        }
        guard let window else { return }
        window.title = StartupText.windowTitle()
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        // Ordering the window can precede the WindowServer's first occlusion update.
        updateLiveVisibility(.shown)
        store.scan()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        updateLiveVisibility(.occlusionChanged(visible: window.occlusionState.contains(.visible)))
    }

    func windowDidBecomeKey(_ notification: Notification) { updateLiveVisibility(.becameKey) }
    func windowDidMiniaturize(_ notification: Notification) { updateLiveVisibility(.miniaturized) }
    func windowDidDeminiaturize(_ notification: Notification) { updateLiveVisibility(.deminiaturized) }
    func windowWillClose(_ notification: Notification) { updateLiveVisibility(.closed) }

    private func updateLiveVisibility(_ event: StartupWindowVisibility.Event) {
        StartupItemsStore.shared.setLiveVisible(visibility.update(event))
    }
}

struct StartupRow: View {
    let text: StartupRowText
    let accessibility: String
    let openWindow: () -> Void

    var body: some View {
        Button(action: openWindow) {
            HStack(spacing: 5) {
                Image(systemName: "power").font(.system(size: 10)).frame(width: 14)
                Text(text.title).lineLimit(1).fixedSize()
                Spacer(minLength: 8)
                ViewThatFits(in: .horizontal) {
                    if let stale = text.stale {
                        HStack(spacing: 0) {
                            Text(stale + " · ")
                            count
                        }.fixedSize()
                    }
                    count.fixedSize()
                }
                Image(systemName: "chevron.right").font(.system(size: 9))
            }
            .font(.system(size: 11))
            .flyoutSecondary()
            .frame(maxWidth: .infinity)
            .frame(height: CGFloat(SystemPanelLayout.startupHeight - 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
        .accessibilityLabel(accessibility)
        .accessibilityHint(StartupText.rowHint())
    }

    private var count: some View {
        Text(text.count).monospacedDigit().foregroundStyle(Color(nsColor: .labelColor))
    }
}

private enum StartupColors {
    // Blend the system label colors to retain hierarchy and reach 4.5:1 even over selection.
    static let secondary = Color(nsColor: NSColor(name: nil) { appearance in
        var color = NSColor.labelColor
        appearance.performAsCurrentDrawingAppearance {
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            color = NSColor.secondaryLabelColor.blended(withFraction: dark ? 0.18 : 0.27, of: .labelColor) ?? .labelColor
        }
        return color
    })
}

private enum StartupJump: Hashable {
    case group(StartupGroupKey), row(String), leftovers, otherFiles
}

private extension StartupItem {
    var isStartupJob: Bool {
        if case .job = definition { return true }
        return false
    }

    var hasStartupDetails: Bool {
        isStartupJob && target != .notFound
    }
}

private struct StartupRowFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct StartupWindowView: View {
    @ObservedObject private var store: StartupItemsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var listFocused: Bool
    @State private var selection: String?
    @State private var inspectorShown: Bool
    @State private var otherExpanded: Bool
    @State private var finderError = false
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var viewportSize: CGSize = .zero
    private let technicalExpanded: Bool
    private let scrollAnchor: UnitPoint?
    private let focusList: Bool

    init(store: StartupItemsStore, selected: String? = nil, otherExpanded: Bool = false,
         technicalExpanded: Bool = false, scrollAnchor: UnitPoint? = nil, focusList: Bool = true) {
        self.store = store
        _selection = State(initialValue: selected)
        _inspectorShown = State(initialValue: selected != nil)
        _otherExpanded = State(initialValue: otherExpanded)
        self.technicalExpanded = technicalExpanded
        self.scrollAnchor = scrollAnchor
        self.focusList = focusList
    }

    var body: some View {
        HStack(spacing: 0) {
            mainContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if inspectorShown {
                Divider()
                inspector.frame(width: 340)
                    .frame(maxHeight: .infinity)
                    .background { VisualEffect(material: .sidebar) }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            Button(StartupText.showInspector()) { toggleInspector() }
                .keyboardShortcut("i")
                .frame(width: 0, height: 0)
                .opacity(0)
                .focusable(false)
                .accessibilityHidden(true)
        }
        .onKeyPress(.escape) {
            if inspectorShown { closeInspector() }
            return .handled
        }
        .defaultFocus($listFocused, focusList)
        .alert(StartupText.finderUnavailable(), isPresented: $finderError) {
            Button(tx("OK", "Aceptar"), role: .cancel) {}
        }
    }

    @ViewBuilder private var mainContent: some View {
        if let published = store.publishedInventory {
            let result = published.result
            if result.unavailableFolders.count == StartupDomain.allCases.count {
                ContentUnavailableView {
                    Label(StartupText.allFailedTitle(), systemImage: "folder.badge.questionmark").foregroundStyle(StartupColors.secondary)
                } description: {
                    Text(StartupText.allFailedBody()).foregroundStyle(StartupColors.secondary)
                } actions: {
                    StartupScanButton(store: store)
                }
            } else {
                inventory(published)
            }
        } else {
            StartupScanningView()
        }
    }

    private func inventory(_ published: StartupItemsStore.PublishedInventory) -> some View {
        let presentation = published.presentation
        let showEmpty = presentation.groups.isEmpty
        let inspectorOffersSettings = inspectorShown && inspectedItem?.hasStartupDetails == true
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    StartupHeader(store: store, result: published.result, presentation: presentation,
                                  showSettings: !showEmpty && !inspectorOffersSettings) { target in
                        if target == .otherFiles { otherExpanded = true }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            proxy.scrollTo(target, anchor: .top)
                        }
                    }
                    VStack(alignment: .leading, spacing: 28) {
                        if showEmpty {
                            ContentUnavailableView {
                                Label(StartupText.emptyTitle(complete: published.result.isComplete), systemImage: "power")
                                    .foregroundStyle(StartupColors.secondary)
                            } description: {
                                Text(StartupText.emptyBody()).foregroundStyle(StartupColors.secondary)
                            } actions: {
                                StartupSettingsButton(store: store)
                            }
                            .frame(maxWidth: .infinity, minHeight: 272)
                        }
                        if !presentation.groups.isEmpty {
                            LazyVStack(spacing: 12) {
                                ForEach(presentation.groups) { group in
                                    StartupGroupCard(group: group, icon: published.icons[group.key],
                                                     live: groupLive(group)) { item in
                                        itemRow(item, group: group.key)
                                    }
                                    .id(StartupJump.group(group.key))
                                }
                            }
                        }
                        if !presentation.leftovers.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                SectionTitle(text: StartupText.leftoversTitle(), foreground: StartupColors.secondary)
                                StartupSectionNote(StartupText.leftoversNote())
                                fileCard(presentation.leftovers, symbol: "app.dashed", compact: false)
                            }
                            .id(StartupJump.leftovers)
                        }
                        if !presentation.emptyFiles.isEmpty || !presentation.unreadable.isEmpty {
                            otherFiles(presentation)
                                .id(StartupJump.otherFiles)
                        }
                    }
                    .focusable()
                    .focusEffectDisabled()
                    .focused($listFocused)
                    .onAppear { if focusList { listFocused = true } }
                    .onMoveCommand { direction in
                        switch direction {
                        case .up: move(-1, in: presentation, proxy: proxy)
                        case .down: move(1, in: presentation, proxy: proxy)
                        default: break
                        }
                    }
                    .onKeyPress(keys: [.return, .space]) { _ in
                        if selection == nil { move(1, in: presentation, proxy: proxy) }
                        guard selection != nil else { return .ignored }
                        inspectorShown = true
                        return .handled
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            .coordinateSpace(name: "startup-scroll")
            .background {
                GeometryReader { geometry in
                    Color.clear.onChange(of: geometry.size, initial: true) { _, size in viewportSize = size }
                }
            }
            .onPreferenceChange(StartupRowFrames.self) { rowFrames = $0 }
            .defaultScrollAnchor(scrollAnchor)
            .task(id: viewportSize) {
                guard scrollAnchor == nil, viewportSize.width > 0, let selection else { return }
                // Wait for row frames at the new width before checking whether it needs to scroll.
                await Task.yield()
                guard !Task.isCancelled else { return }
                scrollToRowIfNeeded(selection, proxy: proxy, alignToNearestEdge: true)
            }
        }
    }

    private func groupLive(_ group: StartupGroup) -> StartupLiveState? {
        guard case .app = group.key else { return nil }
        return StartupLiveState.group(group.items.map { store.liveStates[$0.id, default: .unknown] })
    }

    private func itemRow(_ item: StartupItem, group: StartupGroupKey? = nil, symbol: String? = nil,
                         compact: Bool = false) -> some View {
        StartupItemRow(item: item, group: group, symbol: symbol, compact: compact,
                       live: item.displayedLiveState(store.liveStates[item.id]),
                       selected: selection == item.id, focused: listFocused, select: {
            guard selection != item.id || !inspectorShown else { return }
            listFocused = true
            selection = item.id
            inspectorShown = true
        }, reveal: { reveal(item) })
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: StartupRowFrames.self,
                                       value: [item.id: geometry.frame(in: .named("startup-scroll"))])
            }
        }
        .id(StartupJump.row(item.id))
    }

    private func fileCard(_ items: [StartupItem], symbol: String, compact: Bool) -> some View {
        Card {
            ForEach(items) { item in
                if item.id != items.first?.id { RowDivider() }
                itemRow(item, symbol: symbol, compact: compact)
            }
        }
    }

    private func otherFiles(_ presentation: StartupPresentation) -> some View {
        DisclosureGroup(isExpanded: $otherExpanded) {
            VStack(alignment: .leading, spacing: 16) {
                if !presentation.emptyFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        fileTitle(StartupText.emptyFilesTitle(presentation.emptyFiles.count))
                        StartupSectionNote(StartupText.emptyFilesNote())
                        fileCard(presentation.emptyFiles, symbol: "doc", compact: true)
                    }
                }
                if !presentation.unreadable.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        fileTitle(StartupText.unreadableTitle(presentation.unreadable.count))
                        StartupSectionNote(StartupText.unreadableNote(presentation.unreadable.count))
                        fileCard(presentation.unreadable, symbol: "doc.questionmark", compact: true)
                    }
                }
            }
            .padding(.top, 12)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(StartupText.otherFilesTitle(presentation.emptyFiles.count + presentation.unreadable.count))
                    .font(.system(size: 13, weight: .semibold))
                StartupSectionNote(StartupText.otherFilesNote())
            }
        }
    }

    private func fileTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private var inspectedItem: StartupItem? {
        store.publishedInventory?.result.items.first { $0.id == selection }
    }

    private var inspector: some View {
        let published = store.publishedInventory
        let group = published?.presentation.groups.first { $0.items.contains { $0.id == selection } }
        return StartupInspector(item: inspectedItem, group: group, icon: group.flatMap { published?.icons[$0.key] },
                                appNames: published?.appNames ?? [:], gone: selection != nil,
                                live: inspectedItem.flatMap { $0.displayedLiveState(store.liveStates[$0.id]) },
                                store: store, close: closeInspector, reveal: reveal,
                                technicalExpanded: technicalExpanded)
            .id(selection)
    }

    private func move(_ step: Int, in presentation: StartupPresentation, proxy: ScrollViewProxy) {
        var rows = presentation.groups.flatMap(\.items) + presentation.leftovers
        if otherExpanded { rows += presentation.emptyFiles + presentation.unreadable }
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selection }.map { max(0, min(rows.count - 1, $0 + step)) }
        let row = rows[index ?? (step > 0 ? 0 : rows.count - 1)]
        selection = row.id
        scrollToRowIfNeeded(row.id, proxy: proxy)
    }

    private func scrollToRowIfNeeded(_ id: String, proxy: ScrollViewProxy, alignToNearestEdge: Bool = false) {
        var anchor = UnitPoint.center
        if let frame = rowFrames[id] {
            if frame.minY >= 0, frame.maxY <= viewportSize.height { return }
            if alignToNearestEdge { anchor = frame.minY < 0 ? .top : .bottom }
        }
        proxy.scrollTo(StartupJump.row(id), anchor: anchor)
    }

    private func toggleInspector() {
        if inspectorShown { closeInspector() }
        else { inspectorShown = true }
    }

    private func closeInspector() {
        inspectorShown = false
        selection = nil
        listFocused = true
    }

    private func reveal(_ item: StartupItem) {
        store.reveal(item) { finderError = true }
    }
}

private struct StartupScanButton: View {
    @ObservedObject var store: StartupItemsStore

    var body: some View {
        Button { store.scan() } label: {
            if store.scanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(StartupText.checking())
                }
            } else {
                Label(StartupText.checkAgain(), systemImage: "arrow.clockwise")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .keyboardShortcut("r")
        .disabled(store.scanning)
        .fixedSize()
    }
}

private struct StartupSettingsButton: View {
    let store: StartupItemsStore
    var fullWidth = false

    var body: some View {
        Button { store.openLoginItemsSettings() } label: {
            Label(StartupText.openLoginItems(), systemImage: "gearshape").fixedSize()
                .frame(maxWidth: fullWidth ? .infinity : nil)
        }
        .buttonStyle(.bordered)
    }
}

private struct StartupSectionNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(StartupColors.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct StartupHeader: View {
    @ObservedObject var store: StartupItemsStore
    let result: StartupScanResult
    let presentation: StartupPresentation
    let showSettings: Bool
    let jump: (StartupJump) -> Void
    @State private var showingCoverage = false

    private var title: String {
        let count = presentation.counts.starting
        return result.isComplete ? StartupText.headerTitle(count) : StartupText.headerTitleAtLeast(count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        heading(size: 22).fixedSize()
                        Spacer(minLength: 0)
                        actions
                    }
                    checkedTime
                }
                VStack(alignment: .leading, spacing: 6) {
                    heading(size: 18)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            checkedTime
                            Spacer(minLength: 0)
                            actions
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            actions
                            checkedTime
                        }
                    }
                }
            }
            StartupSectionNote(StartupText.headerSubtitle()).frame(maxWidth: 560, alignment: .leading)
            if let summary = result.liveSummary(for: store.liveStates) {
                StartupSectionNote(summary)
            }
            Button { showingCoverage.toggle() } label: {
                Label(StartupText.whatCalaChecks(), systemImage: "info.circle")
                    .labelStyle(.titleAndIcon)
            }
            .font(.system(size: 11.5))
            .buttonStyle(.link)
            .popover(isPresented: $showingCoverage, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(StartupText.whatCalaChecksBody()).fixedSize(horizontal: false, vertical: true)
                    folderPaths(StartupDomain.allCases).textSelection(.enabled)
                }.padding(14).frame(width: 340)
            }
            if !result.isComplete {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(StartupColors.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(StartupText.noticeIncomplete(result.unavailableFolders.count))
                            .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        folderPaths(result.unavailableFolders.map(\.folder.domain))
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
            }
            if !chips.isEmpty {
                StartupChipLayout { chipButtons }.padding(.top, 4)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if showSettings { StartupSettingsButton(store: store) }
            StartupScanButton(store: store)
        }.fixedSize()
    }

    private var checkedTime: some View {
        Text(StartupText.checkedAt(result.date))
            .font(.system(size: 11.5)).foregroundStyle(StartupColors.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func heading(size: CGFloat) -> some View {
        Text(title).font(.system(size: size, weight: .bold)).monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func folderPaths(_ domains: [StartupDomain]) -> some View {
        Text(domains.map { StartupText.folder($0) }.joined(separator: "\n"))
            .font(.system(size: 11, design: .monospaced)).foregroundStyle(StartupColors.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private struct Chip: Identifiable {
        let id: StartupJump
        let text: String
        let symbol: String
        var attention = false
    }

    private var chips: [Chip] {
        let counts = presentation.counts
        var chips: [Chip] = []
        if counts.leftovers > 0 {
            chips.append(Chip(id: .leftovers, text: StartupText.chipLeftovers(counts.leftovers), symbol: "app.dashed"))
        }
        if counts.unknownAuthor > 0 {
            let key: StartupGroupKey = presentation.groups.contains { $0.key == .unknownInAccount } ? .unknownInAccount : .unknownAuthor
            chips.append(Chip(id: .group(key), text: StartupText.chipUnknown(counts.unknownAuthor),
                              symbol: "questionmark.circle", attention: true))
        }
        if counts.invalidSignature > 0 {
            chips.append(Chip(id: .group(.invalidSignature), text: StartupText.chipInvalid(counts.invalidSignature),
                              symbol: "exclamationmark.shield", attention: true))
        }
        if counts.notChecked > 0 {
            chips.append(Chip(id: .group(.notVerified), text: StartupText.chipNotChecked(counts.notChecked), symbol: "eye.slash"))
        }
        return chips
    }

    private var chipButtons: some View {
        ForEach(chips) { chip in
            StartupChip(text: chip.text, symbol: chip.symbol, attention: chip.attention) { jump(chip.id) }
        }
    }
}

private struct StartupChipLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (frames, height) = flow(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (frames, _) = flow(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func flow(width: CGFloat, subviews: Subviews) -> ([CGRect], CGFloat) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        let frames = subviews.map { subview in
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + 6
                rowHeight = 0
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
        return (frames, y + rowHeight)
    }
}

private struct StartupChip: View {
    let text: String
    let symbol: String
    let attention: Bool
    let jump: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    var body: some View {
        Button(action: jump) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11))
                    .foregroundStyle(attention ? StatusColor.color(.attention) : .secondary)
                    .accessibilityHidden(true)
                Text(text).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10).frame(height: 24)
            .background(.primary.opacity(hovered ? 0.10 : 0.06), in: Capsule())
            .overlay { if contrast == .increased { Capsule().strokeBorder(.primary.opacity(0.25), lineWidth: 0.5) } }
        }
        .buttonStyle(.plainPointer)
        .onHover { hovered = $0 }
        .accessibilityLabel(text)
        .accessibilityHint(StartupText.chipHint())
    }
}

private struct StartupGroupCard<Row: View>: View {
    let group: StartupGroup
    let icon: NSImage?
    let live: StartupLiveState?
    @ViewBuilder var row: (StartupItem) -> Row

    var body: some View {
        Card {
            HStack(spacing: 12) {
                StartupAppIcon(image: icon, symbol: group.key.symbol, size: 28, attention: group.attention)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.title).font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).help(group.title)
                    Text(group.subtitle).font(.system(size: 11.5)).foregroundStyle(StartupColors.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let live {
                        Text(StartupText.liveDetails(live)).font(.system(size: 11.5))
                            .foregroundStyle(StartupColors.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minHeight: 52)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ForEach(group.items) { item in
                Divider().padding(.leading, 54)
                row(item)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(group.attention ? group.title : "")
    }

    private var accessibilityTitle: String {
        var parts = [group.title]
        if case .app = group.key, let item = group.items.first,
           let developer = StartupText.signerName(item), developer != group.title {
            parts.append(developer)
        }
        parts.append(StartupText.groupCount(group.items.count))
        return parts.joined(separator: ", ")
    }
}

private extension StartupGroupKey {
    var symbol: String {
        switch self {
        case .app, .developer: return "app.badge.checkmark"
        case .apple: return "gearshape.2.fill"
        case .notVerified: return "eye.slash.fill"
        case .unknownInAccount: return "person.crop.circle.badge.questionmark"
        case .unknownAuthor: return "questionmark.app.dashed"
        case .invalidSignature: return "exclamationmark.shield.fill"
        }
    }
}

private struct StartupAppIcon: View {
    let image: NSImage?
    let symbol: String
    let size: CGFloat
    var attention = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                    ?? NSImage(systemSymbolName: symbol.hasPrefix("doc") ? "doc.text" : "questionmark.app",
                               accessibilityDescription: nil)
                RoundedRectangle(cornerRadius: size / 4).fill(Color.gray.gradient)
                    .overlay {
                        if let icon {
                            Image(nsImage: icon).resizable().scaledToFit()
                                .frame(width: size / 2, height: size / 2)
                                .font(.system(size: size / 2, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .topTrailing) {
            if attention { Circle().fill(StatusColor.color(.attention)).frame(width: 7, height: 7) }
        }
        .accessibilityHidden(true)
    }
}

private struct StartupBadge: View {
    let text: String
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Text(text).font(.system(size: 10.5, weight: .medium)).foregroundStyle(StartupColors.secondary)
            .padding(.horizontal, 6).frame(height: 18)
            .background(.primary.opacity(0.06), in: Capsule())
            .overlay { if contrast == .increased { Capsule().strokeBorder(.primary.opacity(0.25), lineWidth: 0.5) } }
            .fixedSize()
    }
}

private struct StartupItemRow: View {
    let item: StartupItem
    let group: StartupGroupKey?
    let symbol: String?
    let compact: Bool
    let live: StartupLiveState?
    let selected: Bool
    let focused: Bool
    let select: () -> Void
    let reveal: () -> Void
    @State private var hovered = false

    private var name: String { StartupText.displayName(of: item) }
    private var subtitle: String {
        let reason = StartupText.shortReason(item)
        guard let live else { return reason }
        return reason + " · " + StartupText.liveDetails(live)
    }
    private var badges: [String] { StartupText.badges(for: item, inGroup: group) }
    private var showingInfo: Bool { hovered || selected }

    var body: some View {
        accessibleButton
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hovered ? 0.045 : 0))
                .padding(.vertical, 2)
        }
        .overlay {
            if selected && focused {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2).padding(.vertical, 2)
            }
        }
        .overlay(alignment: .trailing) {
            if showingInfo {
                Button(action: select) {
                    Image(systemName: "info.circle").font(.system(size: 14)).frame(width: 16, height: 16)
                }
                .buttonStyle(.plainPointer)
                .foregroundStyle(StartupColors.secondary)
                .focusable(false)
                .help(StartupText.whatIsThis())
                .accessibilityHidden(true)
                .padding(.trailing, 10)
            }
        }
        .padding(.horizontal, 4)
        .onHover { hovered = $0 }
        .contextMenu {
            Button(StartupText.whatIsThis(), action: select)
            Button(StartupText.showInFinder(), action: reveal).disabled(!item.canReveal)
        }
    }

    private var accessibleButton: some View {
        Button(action: select) { rowContent }
            .buttonStyle(.plainPointer)
            .focusable(false)
            .help(name == StartupText.label(of: item) ? name : name + "\n" + StartupText.label(of: item))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(name + ", " + subtitle)
            .accessibilityValue(badges.joined(separator: ", "))
            .accessibilityHint(StartupText.itemHint())
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction(.default, select)
            .accessibilityActions {
                if item.canReveal { Button(StartupText.showInFinder(), action: reveal) }
            }
    }

    private var rowContent: some View {
        HStack(spacing: 8) {
            if let symbol {
                StartupAppIcon(image: nil, symbol: symbol, size: compact ? 16 : 20)
            }
            if compact {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        nameLabel.frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
                        subtitleLabel.fixedSize()
                    }
                    programText
                }
                .padding(.trailing, 24)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    programText.padding(.trailing, 24)
                    if !badges.isEmpty { StartupChipLayout(spacing: 4) { badgeLabels } }
                }
            }
        }
        .padding(.leading, symbol == nil ? 50 : 10)
        .padding(.trailing, 8)
        .padding(.vertical, compact ? 4 : 7)
        .frame(minHeight: compact ? 32 : 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var programText: some View {
        VStack(alignment: .leading, spacing: 2) {
            nameLabel
            subtitleLabel
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var nameLabel: some View {
        Text(name).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
    }

    private var subtitleLabel: some View {
        Text(subtitle).font(.system(size: 11.5)).foregroundStyle(StartupColors.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var badgeLabels: some View {
        ForEach(badges, id: \.self) { StartupBadge(text: $0) }
    }
}

private struct StartupInspector: View {
    let item: StartupItem?
    let group: StartupGroup?
    let icon: NSImage?
    let appNames: [String: String]
    let gone: Bool
    let live: StartupLiveState?
    let store: StartupItemsStore
    let close: () -> Void
    let reveal: (StartupItem) -> Void
    @State var technicalExpanded: Bool
    private enum ScrollTarget: Hashable { case technicalDetails }

    var body: some View {
        Group {
            if let item {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            heading(item)
                            Divider()
                            if let live {
                                liveDetails(live)
                                Divider()
                            }
                            details(item)
                            Divider()
                            StartupTechnicalDetails(item: item, expanded: $technicalExpanded)
                                .id(ScrollTarget.technicalDetails)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                    }
                    .onChange(of: technicalExpanded, initial: true) { _, expanded in
                        if expanded { proxy.scrollTo(ScrollTarget.technicalDetails, anchor: .top) }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label(gone ? StartupText.inspectorGone() : StartupText.inspectorEmptyTitle(),
                          systemImage: "sidebar.right")
                } description: {
                    if !gone { Text(StartupText.inspectorEmptyBody()) }
                }
                .overlay(alignment: .topTrailing) { closeButton.padding(20) }
            }
        }
    }

    private func liveDetails(_ live: StartupLiveState) -> some View {
        field(StartupText.liveNow()) {
            Text(StartupText.liveStatus(live))
            if case .running(let memory, let cpu, let count, let complete, _) = live {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                    liveMetric(StartupText.liveMemoryLabel(), memory.map { StartupText.liveMemory($0) })
                    liveMetric(StartupText.liveCPULabel(), cpu.map { StartupText.liveCPU($0) })
                }
                if count > 1, complete || memory != nil { Text(StartupText.liveProcessCount(count)) }
            }
            if let note = StartupText.liveNote(live) { StartupSectionNote(note) }
        }
    }

    private func liveMetric(_ label: String, _ value: String?) -> some View {
        GridRow {
            Text(label).foregroundStyle(StartupColors.secondary)
            Text(value ?? StartupText.liveUnavailable()).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "sidebar.right").font(.system(size: 15))
        }
        .buttonStyle(.plainPointer)
        .foregroundStyle(StartupColors.secondary)
        .help(StartupText.hideInspector())
        .accessibilityLabel(StartupText.hideInspector())
    }

    private func heading(_ item: StartupItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top) {
                StartupAppIcon(image: icon, symbol: group?.key.symbol ?? standaloneSymbol(item),
                               size: 48, attention: group?.attention == true)
                Spacer()
                closeButton
            }
            Text(StartupText.displayName(of: item)).font(.system(size: 17, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            let badges = StartupText.badges(for: item, inGroup: group?.key)
            if !badges.isEmpty {
                StartupChipLayout { ForEach(badges, id: \.self) { StartupBadge(text: $0) } }
            }
        }
    }

    @ViewBuilder private func details(_ item: StartupItem) -> some View {
        let isProgram = item.hasStartupDetails
        if isProgram, case .job(let job) = item.definition {
            field(StartupText.whenLabel()) {
                Text(StartupText.when(job, domain: item.domain))
            }
        }
        if isProgram {
            field(StartupText.whoLabel()) {
                let verified = StartupText.signerName(item) != nil
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: verified ? "checkmark.seal" : "questionmark.circle")
                        .foregroundStyle(verified ? StatusColor.color(.ok) : StatusColor.color(.attention))
                        .accessibilityHidden(true)
                    Text(StartupText.whoMade(item))
                }
            }
            field(StartupText.appLabel()) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(StartupText.appValue(item, appNames: appNames))
                    if StartupText.appName(item, appNames: appNames) != nil {
                        Image(systemName: "info.circle").foregroundStyle(StartupColors.secondary)
                            .help(StartupText.appValueHelp())
                            .accessibilityLabel(StartupText.appValueHelp())
                    }
                }
            }
        }
        field(StartupText.whatLabel()) {
            Text(StartupText.whatItIs(item))
            if isProgram {
                if let interpreter = item.interpreter {
                    StartupSectionNote(StartupText.scriptExplanation(hasFile: interpreter.script != nil))
                }
                Text(StartupText.windowsEquivalent(item.domain))
                    .font(.system(size: 11.5)).foregroundStyle(StartupColors.secondary)
            }
        }
        VStack(spacing: 6) {
            Button { reveal(item) } label: {
                Label(StartupText.showInFinder(), systemImage: "folder").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!item.canReveal)
            if !item.canReveal {
                Text(StartupText.finderUnavailable()).font(.system(size: 11)).foregroundStyle(StartupColors.secondary)
            }
            if isProgram { StartupSettingsButton(store: store, fullWidth: true) }
        }
        if isProgram {
            field(StartupText.howToTurnItOffLabel()) {
                StartupSectionNote(StartupText.howToTurnItOff())
                StartupSectionNote(StartupText.unknownPurpose())
            }
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.system(size: 11, weight: .semibold))
                .tracking(0.4).foregroundStyle(StartupColors.secondary).accessibilityAddTraits(.isHeader)
            content().font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func standaloneSymbol(_ item: StartupItem) -> String {
        switch item.definition {
        case .job: return "app.dashed"
        case .placeholder, .incomplete: return "doc"
        case .unreadable: return "doc.questionmark"
        }
    }
}

private struct StartupTechnicalDetails: View {
    let item: StartupItem
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                Label {
                    Text(StartupText.technicalLabel())
                } icon: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 12)
                }
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            .accessibilityValue(expanded ? tx("Expanded", "Expandido") : tx("Collapsed", "Contraído"))

            if expanded { technicalFields }
        }
        .font(.system(size: 13, weight: .semibold))
    }

    private var technicalFields: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
            if case .job = item.definition {
                line(StartupText.techLabel(), StartupText.label(of: item))
                line(StartupText.techKind(), StartupText.techKind(item.domain), mono: false)
            }
            line(StartupText.techFolder(), StartupText.folder(item.domain))
            line(StartupText.techFile(), item.plistPath)
            if case .job = item.definition {
                if let path = StartupText.programPath(item) { line(StartupText.techProgram(), path) }
                line(StartupText.techStatus(), StartupText.target(item.target), mono: false)
                if case .valid(let signer) = item.signature, let team = signer.teamID {
                    line(StartupText.techTeam(), team)
                }
                if let description = StartupText.interpreterDetails(item).first {
                    Text(description).font(.system(size: 11)).foregroundStyle(StartupColors.secondary)
                        .fixedSize(horizontal: false, vertical: true).gridCellColumns(2)
                }
                if let script = item.interpreter?.script, let details = StartupText.interpreterDetails(item).last {
                    line(StartupText.techScript(), details.contains(script) ? details : script)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func line(_ label: String, _ value: String, mono: Bool = true) -> some View {
        GridRow {
            Text(label).font(.system(size: 11)).foregroundStyle(StartupColors.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value).font(.system(size: 11, design: mono ? .monospaced : .default))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct StartupScanningView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Text(StartupText.firstScan()).font(.system(size: 22, weight: .bold))
                        .foregroundStyle(StartupColors.secondary).fixedSize(horizontal: false, vertical: true)
                    ProgressView().controlSize(.small)
                }
                Text(StartupText.checking()).font(.system(size: 13)).foregroundStyle(StartupColors.secondary)
                SystemLoadingPulse {
                    VStack(spacing: 12) {
                        ForEach(0..<3) { _ in
                            Card {
                                HStack(spacing: 12) {
                                    SystemSkeletonMark().frame(width: 28, height: 28)
                                    VStack(alignment: .leading, spacing: 6) {
                                        SystemSkeletonMark().frame(width: 140, height: 10)
                                        SystemSkeletonMark().frame(width: 90, height: 8)
                                    }
                                    Spacer()
                                }.padding(.horizontal, 14).frame(height: 52)
                                Divider().padding(.leading, 54)
                                SystemSkeletonMark().frame(width: 180, height: 8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.leading, 54).frame(height: 44)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(StartupText.firstScan())
    }
}

import AppKit
import SwiftUI

@MainActor
final class StartupWindowController: NSObject, NSWindowDelegate {
    static let shared = StartupWindowController()
    private var window: NSWindow?

    func show() {
        let store = StartupItemsStore.shared
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.delegate = self
            let host = NSHostingView(rootView: StartupWindowView(store: store))
            host.sizingOptions = []
            window.contentView = host
            window.contentMinSize = NSSize(width: 620, height: 460)
            window.center()
            self.window = window
        }
        guard let window else { return }
        window.title = StartupText.windowTitle()
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
        store.scan()
    }
}

struct StartupRow: View {
    let variants: [String]
    let accessibility: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                Image(systemName: "power").font(.system(size: 10))
                ViewThatFits(in: .horizontal) {
                    ForEach(variants.dropLast(), id: \.self) { variant in
                        Text(variant).fixedSize(horizontal: true, vertical: false)
                    }
                    Text(variants.last ?? "").lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(StartupText.review())
                    .fixedSize()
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
}

struct StartupWindowView: View {
    enum Tab { case inventory, guide }

    @ObservedObject private var store: StartupItemsStore
    @State private var tab: Tab
    @State private var selectedItem: StartupItem?
    private let scrollAnchor: UnitPoint?

    init(store: StartupItemsStore, tab: Tab = .inventory, scrollAnchor: UnitPoint? = nil) {
        self.store = store
        _tab = State(initialValue: tab)
        self.scrollAnchor = scrollAnchor
    }

    var body: some View {
        TabView(selection: $tab) {
            inventory
                .tabItem { Text(StartupText.inventoryTab()) }
                .tag(Tab.inventory)
            WindowsGuideView(store: store)
                .tabItem { Text(StartupText.guideTab()) }
                .tag(Tab.guide)
        }
        .padding(16)
        .sheet(item: $selectedItem) { item in
            StartupWhatIsSheet(item: item, store: store, appNames: store.publishedInventory?.appNames ?? [:])
        }
    }

    private var inventory: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let published = store.publishedInventory {
                        let result = published.inventory.result
                        coverageWarnings(result)
                        if result.items.isEmpty && result.isComplete {
                            Text(StartupText.empty())
                        }
                        ForEach(published.inventory.rows) { row in
                            StartupInventoryRowView(row: row, store: store, appNames: published.appNames) {
                                selectedItem = $0
                            }
                        }
                    } else if store.scanning {
                        Text(StartupText.firstScan())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            }
            .defaultScrollAnchor(scrollAnchor)
            Text(StartupText.footerNote())
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(StartupText.intro())
            Text(StartupText.coverage())
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button(StartupText.openSettings(), action: store.openLoginItemsSettings)
                Text(StartupText.readOnly())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if let result = store.publishedInventory?.inventory.result {
                    Text(StartupText.scanned(result.date))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.scanning {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                Button(store.scanning ? StartupText.checking() : StartupText.checkAgain(), action: store.scan)
                    .disabled(store.scanning)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func coverageWarnings(_ result: StartupScanResult) -> some View {
        if result.unavailableFolders.count == StartupDomain.allCases.count {
            Label(StartupText.allFailed(), systemImage: "info.circle")
        } else {
            ForEach(result.unavailableFolders, id: \.folder.domain) { issue in
                Label(StartupText.incomplete(issue.folder.domain), systemImage: "info.circle")
            }
        }
    }

}

private struct StartupInventoryRowView: View {
    let row: StartupInventoryRow
    let store: StartupItemsStore
    let appNames: [String: String]
    let showDetails: (StartupItem) -> Void

    var body: some View {
        switch row {
        case .section(let section, let count):
            Text(StartupText.section(section, count: count))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
        case .placeholdersNote:
            Text(StartupText.placeholdersNote())
                .foregroundStyle(.secondary)
        case .group(let signer, let count):
            Text(StartupText.group(signer, count: count))
                .font(.subheadline.weight(.medium))
                .accessibilityAddTraits(.isHeader)
        case .item(let item):
            StartupItemCard(item: item, appNames: appNames, store: store, showDetails: { showDetails(item) })
        }
    }
}

private extension StartupItem {
    var definitionExplanation: String {
        switch definition {
        case .job: return StartupText.whatItIs(domain)
        case .placeholder: return StartupText.placeholdersNote()
        case .incomplete(let reason): return StartupText.incomplete(reason)
        case .unreadable(let reason): return StartupText.unreadable(reason)
        }
    }
}

struct StartupItemCard: View {
    let item: StartupItem
    let appNames: [String: String]
    let store: StartupItemsStore
    let showDetails: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(StartupText.cardTitle(item, appNames: appNames)).fontWeight(.medium)
            if case .job(let job) = item.definition {
                Text(StartupText.scope(item.domain) + " · " + StartupText.when(job, domain: item.domain))
                    .foregroundStyle(.secondary)
                Text(StartupText.target(item.target))
                ForEach(StartupText.interpreterDetails(item), id: \.self) { detail in
                    Text(detail)
                }
            } else if item.definition != .placeholder {
                Text(item.definitionExplanation)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button(StartupText.whatIsThis(), action: showDetails)
                    .accessibilityLabel(StartupText.cardAction(StartupText.whatIsThis(), item: item))
                StartupFinderButton(item: item, store: store)
            }
            .controlSize(.small)
            .padding(.top, 3)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct StartupWhatIsSheet: View {
    let item: StartupItem
    let store: StartupItemsStore
    let appNames: [String: String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(StartupText.label(of: item))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    field(StartupText.whatItIs(), item.definitionExplanation)
                    if case .job(let job) = item.definition {
                        field(StartupText.signatureLabel(forLauncher: item.interpreter?.launcher != nil),
                              StartupText.signature(item.signature))
                        field(StartupText.associatedAppLabel(), StartupText.associatedApp(item, appNames: appNames))
                        field(StartupText.whenLabel(), StartupText.when(job, domain: item.domain))
                        fileField
                        field(StartupText.programLabel(), StartupText.program(item))
                        ForEach(StartupText.interpreterDetails(item), id: \.self) { detail in
                            Text(detail)
                        }
                        field(StartupText.howToTurnItOffLabel(), StartupText.howToTurnItOff())
                        Button(StartupText.openSettings(), action: store.openLoginItemsSettings)
                        Text(StartupText.sheetNote())
                            .foregroundStyle(.secondary)
                    } else {
                        fileField
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            Divider()
            HStack {
                StartupFinderButton(item: item, store: store, showExplanation: true)
                Spacer()
                Button(StartupText.done()) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540, height: 390)
    }

    private var fileField: some View {
        field(StartupText.fileLabel(), item.plistPath)
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.subheadline.weight(.semibold))
            Text(value)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct StartupFinderButton: View {
    let item: StartupItem
    let store: StartupItemsStore
    var showExplanation = false
    @State private var unavailable = false

    var body: some View {
        let disabled = !item.canReveal
        VStack(alignment: .leading, spacing: 4) {
            Button(StartupText.showInFinder()) {
                unavailable = false
                store.reveal(item) { unavailable = true }
            }
            .disabled(disabled)
            .accessibilityLabel(StartupText.cardAction(StartupText.showInFinder(), item: item))
            .accessibilityHint(disabled ? StartupText.finderUnavailable() : "")
            .help(disabled ? StartupText.finderUnavailable() : "")
            if unavailable || (showExplanation && disabled) {
                Text(StartupText.finderUnavailable())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct WindowsGuideView: View {
    let store: StartupItemsStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                heading(StartupText.whereThingsAre())
                Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
                    ForEach(Array(StartupText.guideRows().enumerated()), id: \.offset) { _, location in
                        GridRow {
                            Text(location.windows).fontWeight(.medium)
                            Text(location.mac)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                HStack {
                    Button(StartupText.openActivityMonitor(), action: store.openActivityMonitor)
                    Button(StartupText.openConsole(), action: store.openConsole)
                    Button(StartupText.openSettings(), action: store.openLoginItemsSettings)
                }
                Divider()
                heading(StartupText.notNeeded())
                ForEach(StartupText.notNeededRows(), id: \.self) { note in
                    Text(note)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }
}

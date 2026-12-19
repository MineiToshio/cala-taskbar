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
    @ObservedObject var store: StartupItemsStore
    @State private var selectedItem: StartupItem?

    var body: some View {
        TabView {
            inventory
                .tabItem { Text(StartupText.inventoryTab()) }
            WindowsGuideView(store: store)
                .tabItem { Text(StartupText.guideTab()) }
        }
        .padding(16)
        .sheet(item: $selectedItem) { item in
            StartupWhatIsSheet(item: item, store: store)
        }
    }

    private var inventory: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let result = store.result {
                        coverageWarnings(result)
                        if result.items.isEmpty && result.isComplete {
                            Text(StartupText.empty())
                        }
                        ForEach(StartupRules.sections(result.items), id: \.section) { section in
                            sectionView(section)
                        }
                    } else if store.scanning {
                        Text(StartupText.firstScan())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            }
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
                if let result = store.result {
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

    private func sectionView(_ section: StartupSectionModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let count = section.groups.reduce(0) { $0 + $1.items.count }
            Text(StartupText.section(section.section, count: count))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if section.section == .placeholders {
                Text(StartupText.placeholdersNote())
                    .foregroundStyle(.secondary)
            }
            ForEach(section.groups, id: \.group) { group in
                if let signer = group.group {
                    Text(StartupText.group(signer, count: group.items.count))
                        .font(.subheadline.weight(.medium))
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(group.items) { item in
                    StartupItemCard(item: item, showDetails: { selectedItem = item }, reveal: { store.reveal(item) })
                }
            }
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
    let showDetails: () -> Void
    let reveal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(StartupText.cardTitle(item)).fontWeight(.medium)
            if case .job(let job) = item.definition {
                Text(StartupText.scope(item.domain) + " · " + StartupText.when(job, domain: item.domain))
                    .foregroundStyle(.secondary)
                Text(StartupText.target(item.target))
                if let interpreter = item.interpreter {
                    Text(StartupText.interpreter(interpreter))
                    if let script = interpreter.script {
                        Text(StartupText.script(script, state: item.scriptTarget ?? .undetermined))
                    }
                }
            } else if item.definition != .placeholder {
                Text(item.definitionExplanation)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button(StartupText.whatIsThis(), action: showDetails)
                Button(StartupText.showInFinder(), action: reveal)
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
                        field(StartupText.signatureLabel(), StartupText.signature(item.signature))
                        field(StartupText.associatedAppLabel(), StartupText.associatedApp(item))
                        field(StartupText.whenLabel(), StartupText.when(job, domain: item.domain))
                        fileField
                        field(StartupText.programLabel(), StartupText.program(item))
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
                Button(StartupText.showInFinder()) { store.reveal(item) }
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

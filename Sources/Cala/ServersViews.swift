import SwiftUI
import AppKit

func serversTrayTitle(_ count: Int) -> String {
    count == 0 ? tx("Local servers · none running", "Servidores locales · ninguno en marcha")
        : tx("Local servers · \(count) running", "Servidores locales · \(count) en marcha")
}

struct ServersTrayGlyph: View {
    let count: Int

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: "server.rack").font(.system(size: 13))
            if count > 0 {
                Text(count > 99 ? "99+" : String(count))
                    .font(.system(size: 9.5, weight: .medium)).monospacedDigit().lineLimit(1)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Panel

/// Local servers grouped by project: what each one is, its port, memory and uptime, with open, stop and the
/// project's folder one click away.
struct ServersPane: View {
    let availableHeight: CGFloat
    @ObservedObject private var service = ServersService.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeAccent) private var accent
    @State private var listHeight: CGFloat = 60
    @State private var confirmStopAll = false

    private var dark: Bool { scheme == .dark }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let servers = service.servers {
                if servers.isEmpty {
                    empty
                } else {
                    ScrollView {
                        let ordered = ServersLogic.ordered(servers)
                        let apps = ordered.filter(\.kind.web), databases = ordered.filter { !$0.kind.web }
                        let both = !apps.isEmpty && !databases.isEmpty
                        VStack(alignment: .leading, spacing: 1) {
                            if both { caption(tx("Apps", "Apps"), first: true) }
                            ForEach(apps) { row($0) }
                            if both { caption(tx("Databases", "Bases de datos"), first: false) }
                            ForEach(databases) { row($0) }
                        }
                        .padding(5).flyoutSection()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { listHeight = $0 }
                    }
                    .frame(height: min(max(1, listHeight), min(440, max(80, availableHeight - 160))))
                    if servers.count > 1 { footer(servers) }
                }
            } else {
                HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }.padding(.vertical, 20)
            }
        }
        .onAppear { service.panelOpened() }
        .onDisappear { service.panelClosed(); confirmStopAll = false }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { _ in
            NotificationCenter.default.post(name: .flyoutRefit, object: nil)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(tx("Local servers", "Servidores locales")).font(.system(size: 14, weight: .semibold))
            Spacer()
            if let servers = service.servers, !servers.isEmpty {
                let memory = servers.reduce(UInt64(0)) { $0 + $1.memory }
                Text(tx("\(servers.count) running · \(ServersLogic.memoryText(memory))",
                        "\(servers.count) en marcha · \(ServersLogic.memoryText(memory))"))
                    .font(.system(size: 11.5)).monospacedDigit().flyoutSecondary()
            }
            Button { Task { await service.refresh() } } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer).flyoutSecondary()
            .help(tx("Refresh", "Actualizar")).accessibilityLabel(tx("Refresh", "Actualizar"))
        }
        .frame(minHeight: 22)
    }

    private var empty: some View {
        VStack(spacing: 5) {
            Image(systemName: "server.rack").font(.system(size: 21)).flyoutSecondary().accessibilityHidden(true)
            Text(tx("No servers running", "No hay servidores en marcha")).font(.system(size: 13, weight: .medium))
            Text(tx("Start one with npm run dev or a database and it shows up here.",
                    "Cuando inicies uno con npm run dev o una base de datos, aparecerá aquí."))
                .font(.system(size: 11)).flyoutTertiary().multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity).padding(14).flyoutSection()
    }

    /// A quiet label between apps and databases, shown only when both are running.
    private func caption(_ text: String, first: Bool) -> some View {
        Text(text.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.4).flyoutTertiary()
            .padding(.horizontal, 6).padding(.top, first ? 3 : 9).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func rowMenu(_ server: LocalServer, visible: Bool) -> some View {
        Menu {
            ForEach(Array(actionGroups(server).enumerated()), id: \.offset) { groupIndex, group in
                if groupIndex > 0 { Divider() }
                ForEach(group, id: \.title) { item in
                    Button(action: item.run) { Text(verbatim: item.title) }
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).frame(width: 20, height: 22)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 20, height: 22)
        .tint(FlyoutStyle.secondary(dark: dark))
        .opacity(visible ? 1 : 0)
        .help(tx("More", "Más")).accessibilityLabel(tx("More actions", "Más acciones"))
    }

    private func row(_ server: LocalServer) -> some View {
        let stopping = service.stopping.contains(server.pid)
        let stubborn = service.stubborn.contains(server.pid)
        return ServersHoverRow { hovered in
            HStack(spacing: 8) {
                Image(systemName: server.kind.symbol).font(.system(size: 12))
                    .foregroundStyle(server.kind.known ? accent : FlyoutStyle.secondary(dark: dark))
                    .frame(width: 18).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(server.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        if server.exposed {
                            Image(systemName: "wifi").font(.system(size: 9, weight: .semibold)).flyoutSecondary()
                                .help(tx("Reachable from other devices on your network",
                                         "Accesible desde otros dispositivos de tu red"))
                        }
                    }
                    Text(subtitle(server)).font(.system(size: 11)).flyoutSecondary().lineLimit(1).truncationMode(.tail)
                    if service.homebrewKept.contains(server.pid) {
                        Text(tx("If you stop it, Homebrew starts it again.", "Si lo detienes, Homebrew lo inicia de nuevo."))
                            .font(.system(size: 11)).flyoutTertiary().fixedSize(horizontal: false, vertical: true)
                    }
                }
                .layoutPriority(1)
                .help(details(server))
                Spacer(minLength: 4)
                portPill(server)
                if stopping {
                    ProgressView().controlSize(.small).frame(width: 22)
                } else if stubborn {
                    Button(tx("Force Quit", "Forzar")) { service.forceQuit(server) }
                        .buttonStyle(.plainPointer).font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .foregroundStyle(.white)
                        .background(StatusColor.color(.critical, dark: dark), in: Capsule())
                        .help(tx("It did not stop. Force it to quit.", "No se detuvo. Fuerza el cierre."))
                } else {
                    Button { service.stop(server) } label: {
                        Image(systemName: "stop.fill").font(.system(size: 10, weight: .medium))
                            .frame(width: 22, height: 23).contentShape(Rectangle())
                    }
                    .buttonStyle(.plainPointer).flyoutSecondary()
                    .help(tx("Stop", "Detener")).accessibilityLabel(tx("Stop \(server.name)", "Detener \(server.name)"))
                }
                rowMenu(server, visible: hovered)
            }
        }
        .accessibilityElement(children: .contain)
        .widgetContextMenu { contextMenu(server) }
    }

    private func actionGroups(_ server: LocalServer) -> [[BlockItem]] {
        var addressing: [BlockItem] = []
        if server.url != nil {
            addressing.append(BlockItem(tx("Open in Browser", "Abrir en el navegador")) { act { service.open(server) } })
        }
        addressing.append(BlockItem(tx("Copy Address", "Copiar dirección")) { service.copyAddress(server) })
        var groups = [addressing]
        if server.folder != nil {
            var folder: [BlockItem] = []
            if let editor = service.editor {
                folder.append(BlockItem(tx("Open in \(editor.name)", "Abrir en \(editor.name)")) { act { service.openInEditor(server) } })
            }
            folder.append(BlockItem(tx("Open in Terminal", "Abrir en Terminal")) { act { service.openTerminal(server) } })
            folder.append(BlockItem(tx("Show in Finder", "Mostrar en Finder")) { act { service.reveal(server) } })
            groups.append(folder)
        }
        groups.append([
            BlockItem(tx("Stop", "Detener")) { service.stop(server) },
            BlockItem(tx("Force Quit", "Forzar cierre")) { service.forceQuit(server) }
        ])
        return groups
    }

    private func contextMenu(_ server: LocalServer) -> NSMenu {
        let menu = NSMenu()
        for (index, group) in actionGroups(server).enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            group.forEach(menu.addItem)
        }
        return menu
    }

    @ViewBuilder private func portPill(_ server: LocalServer) -> some View {
        let more = server.ports.count > 1 ? " +\(server.ports.count - 1)" : ""
        let label = HStack(spacing: 3) {
            Text(verbatim: ":\(String(server.port))\(more)").monospacedDigit()
            if server.url != nil { Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold)) }
        }
        .font(.system(size: 10.5, weight: .medium)).padding(.horizontal, 6).padding(.vertical, 3)
        .foregroundStyle(.primary).background(accent.opacity(server.url != nil ? 0.16 : 0.08), in: Capsule())
        .fixedSize()
        let ports = server.ports.map(String.init).joined(separator: ", ")
        if server.url != nil {
            Button { act { service.open(server) } } label: { label }
                .buttonStyle(.plainPointer)
                .help(tx("Open localhost:\(String(server.port)) · ports \(ports)",
                         "Abrir localhost:\(String(server.port)) · puertos \(ports)"))
        } else {
            Button { service.copyAddress(server) } label: { label }
                .buttonStyle(.plainPointer)
                .help(tx("Copy \(server.address) · ports \(ports)", "Copiar \(server.address) · puertos \(ports)"))
        }
    }

    private func subtitle(_ server: LocalServer) -> String {
        var parts = [server.context]
        if let started = server.started { parts.append(ServersLogic.uptimeText(since: started, now: Date())) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Everything else, on hover: the command, the folder, memory and every port.
    private func details(_ server: LocalServer) -> String {
        var lines = [server.command]
        if let folder = server.folder { lines.append((folder as NSString).abbreviatingWithTildeInPath) }
        if let data = server.directory, !server.kind.web, data != server.folder {
            lines.append(tx("Data: ", "Datos: ") + (data as NSString).abbreviatingWithTildeInPath)
        }
        var usage: [String] = []
        if server.memory > 0 { usage.append(ServersLogic.memoryText(server.memory)) }
        usage.append(tx("ports ", "puertos ") + server.ports.map(String.init).joined(separator: ", "))
        lines.append(usage.joined(separator: " · "))
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func footer(_ servers: [LocalServer]) -> some View {
        HStack {
            if confirmStopAll {
                Text(tx("Stop all \(servers.count)?", "¿Detener los \(servers.count)?")).font(.system(size: 12))
                Spacer()
                Button(tx("Cancel", "Cancelar")) { confirmStopAll = false }
                    .buttonStyle(.plainPointer).font(.system(size: 12)).flyoutSecondary()
                Button(tx("Stop all", "Detener todos")) { confirmStopAll = false; service.stopAll() }
                    .buttonStyle(.plainPointer).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StatusColor.color(.critical, dark: dark))
            } else {
                Button { confirmStopAll = true } label: {
                    Label(tx("Stop all", "Detener todos"), systemImage: "stop.circle").font(.system(size: 12))
                }
                .buttonStyle(.plainPointer).flyoutSecondary()
                Spacer()
            }
        }
        .padding(.horizontal, 4).frame(minHeight: 22)
    }

    /// Runs an action that leaves Cala (browser, Finder, Terminal) and closes the panel.
    private func act(_ action: () -> Void) {
        action()
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
    }
}

private struct ServersHoverRow<Content: View>: View {
    @State private var hovered = false
    @ViewBuilder var content: (Bool) -> Content

    var body: some View {
        content(hovered)
            .padding(.horizontal, 5).padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hovered ? 0.09 : 0)))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

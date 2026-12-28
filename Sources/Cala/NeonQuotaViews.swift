import AppKit
import SwiftUI

enum NeonText {
    static var openSettings: String { tx("Open Neon settings", "Abrir configuración de Neon") }
    static var reading: String { tx("Reading Neon projects…", "Leyendo los proyectos de Neon…") }
    private static var staleData: String { tx("Stale data", "Datos vencidos") }
    static var footer: String {
        tx("Free plan limits, per project and cycle: 5 GB and 100 CU-h",
           "Límites del plan gratuito, por proyecto y ciclo: 5 GB y 100 CU-h")
    }

    static func metric(_ metric: NeonQuota.Metric) -> String {
        metric == .transfer ? tx("Transfer", "Transferencia") : tx("Compute", "Cómputo")
    }

    static func left(_ percent: Int) -> String { tx("\(percent)% left", "Queda \(percent)%") }

    static func amount(_ value: Double, _ metric: NeonQuota.Metric, unit: Bool = true) -> String {
        let isTransfer = metric == .transfer
        let scaled = value / (isTransfer ? 1_000_000_000 : 3_600)
        let locale = Locale(identifier: tx("en_US", "es_ES"))
        let digits = isTransfer ? 2 : 1
        let number = scaled.formatted(.number.precision(.fractionLength(0...digits)).locale(locale))
        let zero = 0.formatted(.number.locale(locale))
        let text = value > 0 && number == zero
            ? "<" + (isTransfer ? 0.01 : 0.1).formatted(.number.locale(locale))
            : number
        return unit ? text + (isTransfer ? " GB" : " CU-h") : text
    }

    static func usage(_ used: Double, of limit: Double, metric: NeonQuota.Metric) -> String {
        let used = amount(used, metric, unit: false)
        let total = amount(limit, metric)
        let agreement = metric == .transfer ? "usados" : "usadas"
        return tx("\(used) of \(total) used", "\(used) de \(total) \(agreement)")
    }

    static func free(_ meter: NeonQuota.Meter, limit: Double, remaining: Double) -> String {
        let left = amount(remaining, meter.metric)
        let used = usage(meter.used, of: limit, metric: meter.metric)
        return tx("\(left) left · \(used)", "\(left) libres · \(used)")
    }

    static func other(_ meter: NeonQuota.Meter, plan: NeonQuota.Plan) -> String {
        let used = amount(meter.used, meter.metric)
        let agreement = meter.metric == .transfer ? "usados" : "usadas"
        if plan == .other {
            return tx("\(used) used · No Free plan limit applies", "\(used) \(agreement) · Sin límite del plan gratuito")
        }
        return tx("\(used) used · Plan unknown", "\(used) \(agreement) · Plan desconocido")
    }

    static func date(_ date: Date, time: Bool = false, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: tx("en_US", "es_ES"))
        formatter.timeZone = timeZone
        formatter.dateFormat = time ? tx("MMM d, h:mm a", "d MMM, HH:mm") : tx("MMM d", "d MMM")
        return formatter.string(from: date).replacingOccurrences(of: ".", with: "")
    }

    static func reset(_ end: Date?) -> String {
        guard let end else { return tx("Reset date unavailable", "Fecha de reinicio no disponible") }
        let stamp = date(end, time: true)
        return tx("Resets \(stamp)", "Se reinicia el \(stamp)")
    }

    static func lastRead(_ readAt: Date, now: Date) -> String {
        let calendar = Calendar.current
        var stamp = date(readAt, time: true)
        if calendar.isDate(readAt, inSameDayAs: now) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: tx("en_US", "es_ES"))
            formatter.dateFormat = tx("h:mm a", "HH:mm")
            let time = formatter.string(from: readAt)
            stamp = tx("today at \(time)", "hoy, \(time)")
        }
        return tx("Last read \(stamp)", "Última lectura: \(stamp)")
    }

    static func pace(_ runOut: Date) -> String {
        let day = date(runOut)
        return tx("At this pace it runs out on \(day).", "A este ritmo se agota el \(day).")
    }

    static func partialProjects(_ count: Int) -> String {
        count == 1 ? tx("Couldn’t update 1 project.", "No se pudo actualizar 1 proyecto.")
            : tx("Couldn’t update \(count) projects.", "No se pudieron actualizar \(count) proyectos.")
    }

    static func partialOrganizations(_ count: Int) -> String {
        count == 1 ? tx("Couldn’t read 1 organization.", "No se pudo leer 1 organización.")
            : tx("Couldn’t read \(count) organizations.", "No se pudieron leer \(count) organizaciones.")
    }

    static func problem(_ problem: NeonProblem, connected: Bool = true) -> String {
        switch problem {
        case .toolMissing: tx("Neon CLI isn’t installed.", "Falta instalar Neon CLI.")
        case .nodeMissing: tx("Neon CLI needs Node.js, and Cala couldn’t find it.", "Neon CLI necesita Node.js y Cala no lo encontró.")
        case .nodeOutdated: tx("Neon CLI needs Node.js 20.19 or later.", "Neon CLI necesita Node.js 20.19 o posterior.")
        case .signedOut:
            tx("Your Neon session ended. Sign in again from Terminal.", "Tu sesión de Neon terminó. Vuelve a iniciarla en Terminal.")
        case .offline: tx("Couldn’t reach Neon. Check your connection.", "No se pudo conectar con Neon. Revisa tu conexión.")
        case .timeout: tx("Neon took too long to respond.", "Neon tardó demasiado en responder.")
        case .rateLimited where !connected:
            tx("Neon asked Cala to wait. Try connecting again later.",
               "Neon pidió esperar. Vuelve a intentar conectar más tarde.")
        case .rateLimited:
            tx("Neon asked Cala to wait. It will try again later.", "Neon pidió esperar. Cala lo intentará más tarde.")
        case .unexpected:
            tx("Cala couldn’t read Neon’s response. Try updating Neon CLI.", "Cala no pudo leer la respuesta de Neon. Prueba a actualizar Neon CLI.")
        }
    }

    static func installationProblem(_ problem: NeonProblem) -> Bool {
        [.toolMissing, .nodeMissing, .nodeOutdated].contains(problem)
    }

    static func tray(_ item: NeonQuota.BarItem) -> String {
        let name = metric(item.metric).lowercased()
        let text = tx("Neon: \(item.projectName), \(item.leftPercent)% of \(name) left",
                      "Neon: \(item.projectName), queda \(item.leftPercent)% de \(name)")
        return item.stale ? text + " · " + staleData : text
    }

    static func color(_ level: NeonQuota.Level, muted: Bool, dark: Bool) -> Color {
        if muted { return FlyoutStyle.tertiary(dark: dark) }
        switch level {
        case .ok: return StatusColor.color(.ok, dark: dark)
        case .pace, .warning: return dark ? StatusColor.color(.attention, dark: true) : BarTheme.hex(0x945200)
        case .critical, .limit: return StatusColor.color(.critical, dark: dark)
        }
    }
}

struct NeonPane: View {
    let availableHeight: CGFloat
    let didMeasure: () -> Void
    @ObservedObject private var service = NeonQuotaStore.shared
    @State private var contentHeight: CGFloat?
    @State private var footerHeight: CGFloat = 24

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let now = max(context.date, Date())
            VStack(alignment: .leading, spacing: 10) {
                header(now: now)
                ScrollView {
                    NeonQuotaContent(store: service, now: now, openSettings: openSettings, open: openProject)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
                }
                .frame(height: min(contentHeight ?? 50, max(0, availableHeight - 22 - 20 - footerHeight)))
                VStack(alignment: .leading, spacing: 6) {
                    Divider()
                    Text(NeonText.footer).font(.system(size: 10.5)).flyoutTertiary()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { footerHeight = $0 }
            }
        }
        .onAppear { service.panelOpened() }
        .onChange(of: contentHeight != nil) { _, measured in
            if measured { didMeasure() }
        }
        .onChange(of: service.connected) { _, connected in
            if !connected { NotificationCenter.default.post(name: .flyoutHide, object: nil) }
        }
    }

    private func header(now: Date) -> some View {
        HStack(spacing: 7) {
            NeonMark(size: 13).flyoutSecondary()
            Text(TrayItems.neon.title).font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let readAt = service.snapshot?.readAt {
                Text(NeonText.lastRead(readAt, now: now)).font(.system(size: 11)).monospacedDigit()
                    .flyoutTertiary().fixedSize()
            }
            if service.refreshing {
                ProgressView().controlSize(.mini).frame(width: 22, height: 22)
                    .accessibilityLabel(NeonText.reading)
            } else {
                headerButton("arrow.clockwise", title: tx("Refresh", "Actualizar"), action: service.refresh)
            }
            headerButton("gearshape", title: NeonText.openSettings, action: openSettings)
        }
        .frame(minHeight: 22)
    }

    private func headerButton(_ symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).flyoutSecondary().help(title).accessibilityLabel(title)
    }

    private func openSettings() {
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
        SettingsWindowController.shared.show(detail: .neon)
    }

    private func openProject(_ url: URL) {
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
        NSWorkspace.shared.open(url)
    }
}

private struct NeonQuotaContent: View {
    @ObservedObject var store: NeonQuotaStore
    let now: Date
    let openSettings: () -> Void
    let open: (URL) -> Void
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem = store.problem {
                notice(NeonText.problem(problem), warning: true,
                       settings: NeonText.installationProblem(problem) || problem == .signedOut)
            }
            if let snapshot = store.snapshot {
                if snapshot.unreadProjects > 0 { notice(NeonText.partialProjects(snapshot.unreadProjects), warning: true) }
                if snapshot.unreadOrgs > 0 { notice(NeonText.partialOrganizations(snapshot.unreadOrgs), warning: true) }
                if snapshot.projects.isEmpty && snapshot.unreadOrgs == 0 {
                    notice(tx("There are no Neon projects in this account", "No hay proyectos de Neon en esta cuenta"))
                }
                ForEach(NeonQuota.sorted(snapshot.projects, now: now)) { project in
                    projectCard(project, showOrganization: snapshot.orgCount > 1)
                }
            } else if store.problem == nil || store.refreshing {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Text(NeonText.reading).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12)).foregroundStyle(FlyoutStyle.secondary(dark: dark))
                .modifier(NeonProjectCard())
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func notice(_ text: String, warning: Bool = false, settings: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label {
                Text(text)
            } icon: {
                if warning { Image(systemName: "exclamationmark.triangle") }
                else { NeonMark(size: 12) }
            }
                .font(.system(size: 12))
                .foregroundStyle(warning ? NeonText.color(.warning, muted: false, dark: dark) : FlyoutStyle.secondary(dark: dark))
                .fixedSize(horizontal: false, vertical: true)
            if settings {
                Button(action: openSettings) {
                    Label(NeonText.openSettings, systemImage: "gearshape")
                        .font(.system(size: 11, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plainPointer)
            }
        }
        .modifier(NeonProjectCard())
    }

    private func projectCard(_ project: NeonQuota.Project, showOrganization: Bool) -> some View {
        let freshness = NeonQuota.freshness(project, now: now)
        let reset = NeonText.reset(project.cycle?.end)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.name)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if showOrganization {
                        detail(project.orgName)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if NeonQuota.validID(project.id), let url = URL(string: "https://console.neon.tech/app/projects/\(project.id)") {
                    let title = tx("Open in Neon", "Abrir en Neon")
                    Button { open(url) } label: {
                        Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold))
                            .frame(width: 23, height: 21).contentShape(Rectangle())
                    }
                    .buttonStyle(.plainPointer)
                    .foregroundStyle(FlyoutStyle.secondary(dark: dark))
                    .help(title)
                    .accessibilityLabel(title)
                }
            }
            if project.readAt == nil {
                detail(tx("Couldn’t read this project", "No se pudo leer este proyecto"))
            } else {
                ForEach(NeonQuota.Metric.allCases, id: \.self) { metric in
                    measure(metric, of: project, freshness: freshness, reset: reset)
                }
                if project.plan == .free || project.cycle != nil { detail(reset) }
                if project.lastReadFailed {
                    Text(tx("Couldn’t update this project.", "No se pudo actualizar este proyecto."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(NeonText.color(.warning, muted: false, dark: dark))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if project.lastReadFailed || freshness == .stale, let readAt = project.readAt {
                    detail(NeonText.lastRead(readAt, now: now))
                }
            }
            if freshness == .cycleEnded {
                detail(tx("The cycle ended. Waiting for a new reading.", "El ciclo terminó. Esperando una lectura nueva."))
            }
        }
        .modifier(NeonProjectCard())
    }

    private func measure(_ metric: NeonQuota.Metric, of project: NeonQuota.Project,
                         freshness: NeonQuota.Freshness, reset: String) -> some View {
        let name = NeonText.metric(metric)
        return VStack(alignment: .leading, spacing: 4) {
            if let meter = NeonQuota.meter(metric, of: project, now: now) {
                if let left = meter.leftPercent, let fraction = meter.fraction,
                   let limit = meter.limit, let remaining = meter.remaining {
                    let exhausted = meter.level == .limit
                    let label = exhausted ? tx("Limit reached", "Límite alcanzado") : NeonText.left(left)
                    let amounts = NeonText.free(meter, limit: limit, remaining: remaining)
                    let tint = NeonText.color(meter.level, muted: freshness != .current, dark: dark)
                    let note = quotaNote(meter, freshness: freshness)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            metricName(name)
                            Spacer(minLength: 0)
                            Text(label).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(tint).fixedSize()
                        }
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(tint.opacity(0.17))
                                Capsule().fill(tint).frame(width: geometry.size.width * max(0, 1 - fraction))
                            }
                        }
                        .frame(height: 5)
                        detail(amounts)
                        if let note { detail(note) }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(([name, label, amounts, reset] + [note].compactMap { $0 }).joined(separator: ". "))
                } else {
                    metricName(name)
                    detail(NeonText.other(meter, plan: project.plan))
                }
            } else {
                metricName(name)
                detail(tx("Not available", "No disponible"))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func quotaNote(_ meter: NeonQuota.Meter, freshness: NeonQuota.Freshness) -> String? {
        if meter.level == .limit && freshness != .cycleEnded {
            return tx("Neon may suspend this project until the reset.", "Neon puede suspender este proyecto hasta el reinicio.")
        }
        return meter.runOut.map(NeonText.pace)
    }

    private func metricName(_ name: String) -> some View {
        Text(name).font(.system(size: 12, weight: .medium)).fixedSize(horizontal: false, vertical: true)
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5)).foregroundStyle(FlyoutStyle.tertiary(dark: dark))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct NeonProjectCard: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(FlyoutStyle.card(dark: scheme == .dark), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct NeonTrayFace: View {
    @ObservedObject private var service = NeonQuotaStore.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 3) {
            NeonMark()
            if let item = service.bar {
                Text(item.level == .limit ? tx("Limit", "Límite") : "\(item.leftPercent)%")
                    .font(.system(size: 9.5, weight: .medium)).monospacedDigit().fixedSize()
                    .foregroundStyle(NeonText.color(item.level, muted: item.stale, dark: scheme == .dark))
            }
        }
        .frame(width: 30)
        .accessibilityHidden(true)
    }
}

import AppKit
import SwiftUI

struct UsageResetsPane: View {
    @Environment(\.colorScheme) private var scheme
    @State private var confirmation: Confirmation?
    let providers: [UsageState]
    let now: Date

    private struct Confirmation: Equatable {
        let credit: String
        let scope: UUID
    }

    var body: some View {
        let configured = [UsageProvider.codex, .claude].compactMap { provider in
            providers.first { $0.provider == provider && $0.available }
        }
        if configured.isEmpty {
            Group {
                if providers.contains(where: { $0.enabled && !$0.didDetectSession }) {
                    progress(tx("Checking accounts…", "Comprobando cuentas…"))
                } else {
                    status(tx("Connect Codex or Claude in Settings to view resets.", "Conecta Codex o Claude en Ajustes para ver los restablecimientos."))
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).flyoutSection()
        } else {
            ForEach(configured) { section($0) }
        }
    }

    private func section(_ state: UsageState) -> some View {
        let resets = state.resets
        let rows = resets.inventory?.available(at: now) ?? []
        let count = resets.inventory?.count(at: now) ?? 0
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                ProviderMark(provider: state.provider, colored: false).frame(width: 20, height: 20)
                Text(state.provider.title).font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(count.formatted()).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .accessibilityLabel(tx("\(count) available", "\(count) disponibles"))
                Spacer(minLength: 0)
                if resets.loading && resets.inventory != nil {
                    ProgressView().controlSize(.mini).accessibilityLabel(tx("Refreshing resets", "Actualizando restablecimientos"))
                }
            }
            if let outcome = resets.consume { consumeStatus(outcome) }
            if resets.failed && !resets.loading {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(tx("Couldn’t load resets", "No se pudieron cargar los restablecimientos"), systemImage: "exclamationmark.circle")
                        .font(.system(size: 11)).flyoutSecondary().fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    action(tx("Retry", "Reintentar")) { UsageService.shared.refreshResets(state.provider, retry: true) }
                        .disabled(!state.allowsProviderRequests(at: now)
                                  || !UsageResetRefresh.retry.isDue(at: now, lastAttempt: resets.lastAttempt))
                }
            } else if resets.inventory == nil {
                progress(tx("Loading resets…", "Cargando restablecimientos…"))
            } else if resets.inventory?.eligible == false {
                status(tx("Resets are unavailable for this account.", "Los restablecimientos no están disponibles para esta cuenta."))
            } else if count == 0 {
                status(tx("You have no resets available.", "No tienes restablecimientos disponibles."))
            }
            ForEach(rows) { reset in
                Divider()
                row(reset, state: state)
            }
            if let unlisted = resets.inventory?.unlistedCount, unlisted > 0 {
                status(rows.isEmpty
                       ? tx("See expiration dates on the usage page.", "Consulta las fechas de caducidad en la página de uso.")
                       : tx("See the remaining credits on the usage page.", "Consulta los créditos restantes en la página de uso."))
            }
            Divider()
            Button { openUsage(state.provider) } label: {
                Label(tx("Usage page", "Página de uso"), systemImage: "arrow.up.right")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .buttonStyle(.plainPointer).flyoutSecondary()
            .accessibilityLabel(tx("\(state.provider.title) usage page", "Página de uso de \(state.provider.title)"))
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).flyoutSection()
    }

    private func row(_ reset: UsageReset, state: UsageState) -> some View {
        let urgent = reset.urgent(at: now)
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(reset.kind.title).font(.system(size: 12, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    if reset.count > 1 {
                        Text("×\(reset.count.formatted())").font(.system(size: 11, weight: .semibold))
                            .monospacedDigit().flyoutSecondary().fixedSize()
                            .accessibilityLabel(tx("\(reset.count) resets", "\(reset.count) restablecimientos"))
                    }
                }
                if let detail = reset.kind.detail { status(detail) }
                Label {
                    Text(expiryLabel(reset.expiresAt)).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    if urgent { Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true) }
                }
                .font(.system(size: 10.5, weight: urgent ? .medium : .regular)).monospacedDigit()
                .foregroundStyle(urgent ? StatusColor.color(.attention, dark: scheme == .dark) : FlyoutStyle.secondary(dark: scheme == .dark))
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if state.provider == .claude {
                action(tx("Open in Claude", "Abrir en Claude"), icon: "arrow.up.right") { openUsage(.claude) }
            } else if state.resets.canConsume {
                let selection = Confirmation(credit: reset.id, scope: state.resets.scope)
                let busy = state.fetching || state.resets.loading || state.resets.consume == .pending
                action(tx("Use", "Usar")) { confirmation = selection }
                    .disabled(busy || state.resets.failed)
                    .popover(isPresented: Binding(get: { confirmation == selection }, set: { if !$0 { confirmation = nil } })) {
                        confirm(selection, disabled: busy || state.resets.failed)
                    }
            } else {
                action(tx("Open Codex", "Abrir Codex"), icon: "arrow.up.right") { openUsage(.codex) }
            }
        }
    }

    private func confirm(_ selection: Confirmation, disabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tx("Use this Codex reset?", "¿Usar este restablecimiento de Codex?"))
                .font(.system(size: 13, weight: .semibold))
            Text(tx("Your 5-hour and weekly Codex limits will reset now. This cannot be undone.",
                    "Se restablecerán ahora tus límites de 5 h y semanal de Codex. No se puede deshacer."))
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tx("Cancel", "Cancelar"), role: .cancel) { confirmation = nil }
                Button(tx("Use", "Usar"), role: .destructive) {
                    confirmation = nil
                    UsageService.shared.consumeCodexReset(selection.credit, scope: selection.scope)
                }
                .disabled(disabled)
            }
            .buttonStyle(.bordered)
        }
        .padding(14).frame(width: 270)
    }

    @ViewBuilder
    private func consumeStatus(_ outcome: UsageResetOutcome) -> some View {
        switch outcome {
        case .pending: progress(tx("Using reset…", "Aplicando restablecimiento…"))
        case .reset: status(tx("Codex limits reset.", "Se restablecieron los límites de Codex."))
        case .nothingToReset: status(tx("Codex has no limits to reset right now.", "Codex no tiene límites que restablecer ahora."))
        case .noCredit, .creditUnavailable: status(tx("This Codex reset is no longer available.", "Este restablecimiento de Codex ya no está disponible."))
        case .unsupported: status(tx("Use your credits on the Codex usage page.", "Usa tus créditos en la página de uso de Codex."))
        case .accountChanged: status(tx("Your Codex account changed. Check your available resets.", "Cambió tu cuenta de Codex. Consulta los restablecimientos disponibles."))
        case .uncertain: status(tx("Codex didn’t confirm the reset. Check the usage page or try again.", "Codex no confirmó el restablecimiento. Consulta la página de uso o vuelve a intentarlo."))
        case .failed: status(tx("Couldn’t use this Codex reset. Try again.", "No se pudo aplicar este restablecimiento de Codex. Vuelve a intentarlo."))
        }
    }

    private func status(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).flyoutSecondary().fixedSize(horizontal: false, vertical: true)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini).accessibilityHidden(true)
            status(text)
        }
        .padding(.vertical, 3)
    }

    private func action(_ title: String, icon: String? = nil, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 4) {
                Text(title)
                if let icon { Image(systemName: icon).font(.system(size: 8)).accessibilityHidden(true) }
            }
            .font(.system(size: 10.5, weight: .medium)).fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plainPointer)
    }

    private func expiryLabel(_ expiry: Date?) -> String {
        guard let expiry else { return tx("No expiry date", "Sin fecha de caducidad") }
        let locale = Locale(identifier: appLanguage ?? Locale.current.identifier)
        let relative = RelativeDateTimeFormatter()
        relative.locale = locale
        let distance = relative.localizedString(for: expiry, relativeTo: now)
        let date = expiry.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale))
        return tx("Expires \(distance) · \(date)", "Caduca \(distance) · \(date)")
    }

    private func openUsage(_ provider: UsageProvider) {
        let address = provider == .codex ? "https://chatgpt.com/codex/settings/usage" : "https://claude.ai/settings/usage?highlight=resets"
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
}

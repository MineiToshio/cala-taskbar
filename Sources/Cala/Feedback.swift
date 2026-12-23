import SwiftUI
import AppKit

private extension DiagnosticReport.Settings {
    init(_ config: Config) {
        self.init(autoHide: config.autoHide, hideNativeDock: config.hideNativeDock, hideMenuBar: config.hideMenuBar,
                  switcher: config.switcherEnabled, usage: config.usageEnabled, calendar: config.calendarEnabled,
                  pinnedApps: config.pinned.count, trayBar: config.barTrayIDs.count, trayMore: config.moreTrayIDs.count)
    }
}

extension CrashReporter {
    /// After a relaunch the .ips may take a few seconds to appear.
    static func checkAtLaunch(store: ConfigStore) {
        let attempts = Watchdog.previousRunEnded ? 30 : 1
        func attempt(_ n: Int, scan: Scan) {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (n == 0 ? 6 : 3)) {
                var scan = scan
                guard let crash = pending(scan: &scan) else {
                    if n + 1 < attempts { attempt(n + 1, scan: scan) }
                    return
                }
                markSeen(crash)
                DispatchQueue.main.async {
                    let config = store.config
                    handle(crash, mode: config.crashReports, ask: offer) { crash in
                        guard Telemetry.isConfigured else { return }
                        Telemetry.prepare(settings: .init(config), displays: NSScreen.screens.count, crash: crash) { report in
                            Telemetry.send(kind: .crash, message: "", email: "", report: report) { out in
                                log("feedback: crash report auto-sent ok=\(out.ok)")
                            }
                        }
                    }
                }
            }
        }
        attempt(0, scan: Scan())
    }

    private static func offer(_ crash: Crash) {
        // From the run loop: the alert must not hold the main queue while it is up. Default mode only, so it waits for
        // an alert or menu that is already open instead of opening on top of it.
        RunLoop.main.perform(inModes: [.default]) {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = tx("Cala closed unexpectedly last time", "Cala se cerró inesperadamente la última vez")
            alert.informativeText = tx("Want to help fix it by sending a report? You will see exactly what is sent first and can cancel. It does not include your files, windows or passwords.", "¿Quieres ayudar a arreglarlo enviando un informe? Antes verás exactamente qué se envía y podrás cancelar. No incluye tus archivos, ventanas ni contraseñas.")
            alert.addButton(withTitle: tx("Review and send…", "Ver y enviar…"))
            alert.addButton(withTitle: tx("Don't send", "No enviar"))
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn { FeedbackWindowController.shared.show(crash: crash) }
        }
    }
}

// MARK: - Window

final class FeedbackWindowController {
    static let shared = FeedbackWindowController()
    private var window: NSWindow?

    func show(crash: CrashReporter.Crash? = nil) {
        log("feedback: opening window (crash=\(crash != nil))")
        window?.close()
        // The window takes the size of its content (fixed-height fields, 560 wide): no empty gap before the buttons,
        // and it grows by itself when "Ver exactamente qué se envía" is opened.
        let controller = NSHostingController(rootView: FeedbackView(crash: crash) { [weak self] in self?.window?.close() })
        controller.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: controller)
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.title = tx("Cala · Report a problem", "Cala · Reportar un problema")
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        // The content size is only known after the first layout, so center once it is.
        DispatchQueue.main.async { w.center() }
        log("feedback: window shown frame=\(NSStringFromRect(w.frame)) visible=\(w.isVisible)")
    }
}

struct FeedbackView: View {
    let crash: CrashReporter.Crash?
    let close: () -> Void

    init(crash: CrashReporter.Crash?, close: @escaping () -> Void) {
        self.crash = crash
        self.close = close
    }

    @State private var kind: Telemetry.Kind = .problem
    @State private var message = ""
    @State private var email = ""
    @State private var includeDiagnostics = true
    @State private var report: DiagnosticReport?
    @State private var preparing = false
    @State private var showPreview = false
    @State private var status = ""
    @State private var sending = false
    @State private var sent = false
    @State private var copied = false

    private var effectiveKind: Telemetry.Kind { crash != nil ? .crash : kind }
    private var selectedReport: DiagnosticReport? { includeDiagnostics || crash != nil ? report : nil }
    private var reportReady: Bool { report != nil || (crash == nil && !includeDiagnostics) }
    private var fullText: String { Telemetry.preview(kind: effectiveKind, message: message, email: email, report: selectedReport) }
    private var canSend: Bool { reportReady && !sending && !sent && (crash != nil || message.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10) }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(crash != nil ? tx("What were you doing? (optional)", "¿Qué estabas haciendo? (opcional)") : tx("What happened? What did you expect to happen?", "¿Qué pasó? ¿Qué esperabas que pasara?")).font(.system(size: 12.5, weight: .medium))
                TextEditor(text: $message)
                    .font(.system(size: 13)).scrollContentBackground(.hidden)
                    .padding(6).frame(height: crash != nil ? 56 : 110).fieldBox()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(tx("Your email (optional, only so we can reply)", "Tu correo (opcional, solo para poder responderte)")).font(.system(size: 12.5, weight: .medium))
                TextField(tx("name@email.com", "nombre@correo.com"), text: $email)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .padding(.horizontal, 10).padding(.vertical, 8).fieldBox()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(crash != nil ? tx("Cala closed unexpectedly", "Cala se cerró inesperadamente") : tx("Report a problem", "Reportar un problema")).font(.system(size: 20, weight: .semibold))
                Text(Telemetry.isConfigured
                     ? (crash != nil ? tx("You don't have to write anything: the report already includes the crash and what Cala was doing right before it. Before sending you can see exactly what is included.", "No tienes que escribir nada: el informe ya incluye el fallo y lo que Cala estaba haciendo justo antes. Antes de enviar puedes ver exactamente qué se incluye.")
                                     : tx("What you write goes to whoever develops Cala. Before sending you can see exactly what is included.", "Lo que escribas llega a quien desarrolla Cala. Antes de enviar puedes ver exactamente qué se incluye."))
                     : tx("This version of Cala cannot send reports by itself. Use Copy report and paste it in an e-mail to the developer.", "Esta versión de Cala no puede enviar informes por sí sola. Usa Copiar informe y pégalo en un correo a quien la desarrolla."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if crash == nil {
                Picker("", selection: $kind) {
                    Text(tx("Something is wrong", "Algo falla")).tag(Telemetry.Kind.problem)
                    Text(tx("Suggestion", "Sugerencia")).tag(Telemetry.Kind.suggestion)
                    Text(tx("Other", "Otro")).tag(Telemetry.Kind.other)
                }.pickerStyle(.segmented).labelsHidden().disabled(sending || sent)
            }
            if crash != nil {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tx("Optional: help us with more context", "Opcional: ayúdanos con más contexto")).font(.system(size: 13, weight: .semibold))
                    Text(tx("You can leave everything blank and press Send: the report is already complete.", "Puedes dejar todo en blanco y pulsar Enviar: el informe ya está completo."))
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            fields.disabled(sending || sent)
            if crash == nil {
                Toggle(tx("Include technical information (recommended)", "Incluir información técnica (recomendado)"), isOn: $includeDiagnostics).font(.system(size: 12.5))
                    .disabled(sending || sent)
            }
            // A sheet instead of an inline disclosure: growing this auto-sized window left a gap at the top and
            // squeezed the text to two lines.
            Button { showPreview = true } label: {
                Label(tx("See exactly what is sent…", "Ver exactamente qué se envía…"), systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.link)
            .disabled(!reportReady)
            .sheet(isPresented: $showPreview) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(tx("What is sent", "Lo que se envía")).font(.system(size: 15, weight: .semibold))
                    ScrollView {
                        Text(fullText).font(.system(size: 10.5, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                    HStack {
                        Spacer()
                        Button(tx("Done", "Listo")) { showPreview = false }.keyboardShortcut(.defaultAction)
                    }
                }
                .padding(20)
                .frame(width: 520, height: 420)
            }
            Text(tx("Technical information includes selected app activity and crash details. Your message and optional contact address are included as written.", "La información técnica incluye actividad seleccionada de la app y detalles del fallo. El mensaje y el correo de contacto opcional se incluyen tal como los escribas."))
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !status.isEmpty { Text(status).font(.system(size: 12)).foregroundStyle(sent ? Color.green : StatusColor.color(.attention)).fixedSize(horizontal: false, vertical: true) }
            HStack {
                // Always a way out: without a configured destination (or offline) the report can still be copied and
                // pasted into an e-mail or an issue.
                Button(copied ? tx("Copied", "Copiado") : tx("Copy report", "Copiar informe")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fullText, forType: .string)
                    copied = true
                }
                .disabled(!reportReady)
                .help(tx("Copies exactly what would be sent, so you can paste it anywhere.", "Copia exactamente lo que se enviaría, para pegarlo donde quieras."))
                if crash == nil && !sent && !sending && message.trimmingCharacters(in: .whitespacesAndNewlines).count < 10 && Telemetry.isConfigured {
                    Text(tx("Write at least a short sentence to send.", "Escribe al menos una frase corta para enviar."))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button(sent ? tx("Close", "Cerrar") : tx("Cancel", "Cancelar")) { close() }.keyboardShortcut(.cancelAction)
                if !sent {
                    Button(sending ? tx("Sending…", "Enviando…") : tx("Send", "Enviar")) { send() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(!canSend || !Telemetry.isConfigured)
                }
            }
        }
        .padding(22)
        .frame(width: 560)
        .onAppear {
            guard !preparing, report == nil else { return }
            preparing = true
            Telemetry.prepare(settings: .init(ConfigStore.shared.config), displays: NSScreen.screens.count, crash: crash) { report in
                self.report = report
                preparing = false
            }
        }
    }

    private func send() {
        sending = true; status = ""
        Telemetry.send(kind: effectiveKind, message: message, email: email, report: selectedReport) { out in
            sending = false
            sent = out.ok
            status = out.ok ? tx("Sent. Thank you! This helps improve Cala.", "Enviado. ¡Gracias! Esto ayuda a mejorar Cala.") : tx("Could not send (\(out.detail)). Check your connection and try again.", "No se pudo enviar (\(out.detail)). Revisa tu conexión e inténtalo de nuevo.")
            log("feedback: sent kind=\(effectiveKind.rawValue) ok=\(out.ok)")
        }
    }
}


private extension View {
    /// The same field look for every input in the report window: text background, border and corner radius.
    func fieldBox() -> some View {
        self.background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.2), lineWidth: 1))
    }
}

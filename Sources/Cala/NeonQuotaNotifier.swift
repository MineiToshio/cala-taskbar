import Foundation

@MainActor
enum NeonQuotaNotifier {
    static let deliver: NeonQuotaStore.Deliver = { alert, isCurrent, done in
        CalaNotifications.authorized(unavailable: { done(false) }) { center in
            guard isCurrent(), let latest = ProjectsService.shared.neon.currentAlert(for: alert),
                  let message = message(for: latest) else { done(false); return }
            CalaNotifications.deliver(center, id: latest.notificationID, title: message.title, body: message.body,
                                      completion: done)
        }
    }

    static func message(for alert: NeonQuota.Alert, timeZone: TimeZone = .current) -> (title: String, body: String)? {
        let project = alert.projectName
        let metric = NeonText.metric(alert.metric).lowercased()
        let reset = NeonText.date(alert.cycleEnd, timeZone: timeZone)
        let article = alert.metric == .transfer ? "la" : "el"
        switch alert.level {
        case .ok: return nil
        case .pace:
            guard let runOut = alert.runOut else { return nil }
            let day = NeonText.date(runOut, timeZone: timeZone)
            let used = NeonText.usage(alert.used, of: alert.limit, metric: alert.metric)
            return (tx("\(project) may run out of Neon \(metric)", "\(project) puede agotar \(article) \(metric) de Neon"),
                    tx("\(used). At this pace it runs out on \(day), before the \(reset) reset.",
                       "\(used). A este ritmo se agota el \(day), antes del reinicio del \(reset)."))
        case .warning, .critical:
            let left = alert.leftPercent
            let amount = NeonText.amount(max(0, alert.limit - alert.used), alert.metric)
            return (tx("\(project): \(left)% of Neon \(metric) left", "\(project): queda \(left)% de \(metric) de Neon"),
                    tx("\(amount) left until \(reset).", "\(amount) libres hasta el \(reset)."))
        case .limit:
            let stamp = NeonText.date(alert.cycleEnd, time: true, timeZone: timeZone)
            return (tx("\(project) reached its Neon \(metric) limit", "\(project) alcanzó el límite de \(metric) de Neon"),
                    tx("Neon may suspend it until \(stamp).", "Neon puede suspenderlo hasta el \(stamp)."))
        }
    }
}

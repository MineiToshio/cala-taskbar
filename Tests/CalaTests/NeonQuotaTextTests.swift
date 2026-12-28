import XCTest
@testable import Cala

final class NeonQuotaTextTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    func testQuotaCopyAndSmallValuesInBothLanguages() {
        let saved = appLanguageOverride
        defer { appLanguageOverride = saved }
        let transfer = NeonQuota.Meter(metric: .transfer, used: 3_900_000_000, limit: 5_000_000_000,
                                       level: .warning, runOut: nil)
        let compute = NeonQuota.Meter(metric: .compute, used: 149_400, limit: 360_000, level: .ok, runOut: nil)
        appLanguageOverride = "en"
        XCTAssertEqual(NeonText.left(22), "22% left")
        XCTAssertEqual(NeonText.free(transfer, limit: 5_000_000_000, remaining: 1_100_000_000), "1.1 GB left · 3.9 of 5 GB used")
        XCTAssertEqual(NeonText.free(compute, limit: 360_000, remaining: 210_600), "58.5 CU-h left · 41.5 of 100 CU-h used")
        XCTAssertEqual(NeonText.amount(1, .transfer), "<0.01 GB")
        XCTAssertEqual(NeonText.amount(1, .compute), "<0.1 CU-h")
        XCTAssertEqual(NeonText.amount(0, .transfer), "0 GB")
        appLanguageOverride = "es"
        XCTAssertEqual(NeonText.left(22), "Queda 22%")
        XCTAssertEqual(NeonText.free(transfer, limit: 5_000_000_000, remaining: 1_100_000_000), "1,1 GB libres · 3,9 de 5 GB usados")
        XCTAssertEqual(NeonText.free(compute, limit: 360_000, remaining: 210_600), "58,5 CU-h libres · 41,5 de 100 CU-h usadas")
        XCTAssertEqual(NeonText.amount(1, .transfer), "<0,01 GB")
        XCTAssertEqual(NeonText.amount(1, .compute), "<0,1 CU-h")
        XCTAssertEqual(NeonText.partialProjects(1), "No se pudo actualizar 1 proyecto.")
        XCTAssertEqual(NeonText.partialProjects(2), "No se pudieron actualizar 2 proyectos.")
        XCTAssertEqual(NeonText.partialOrganizations(1), "No se pudo leer 1 organización.")
        XCTAssertEqual(NeonText.partialOrganizations(2), "No se pudieron leer 2 organizaciones.")
        XCTAssertEqual(NeonText.other(transfer, plan: .other), "3,9 GB usados · Sin límite del plan gratuito")
        XCTAssertEqual(NeonText.other(compute, plan: .unknown), "41,5 CU-h usadas · Plan desconocido")
    }

    func testStaleDataAndInitialRateLimitCopyInBothLanguages() {
        let saved = appLanguageOverride
        defer { appLanguageOverride = saved }
        let stale = NeonQuota.BarItem(projectName: "fake-shop", metric: .transfer, level: .warning,
                                     leftPercent: 22, stale: true)
        appLanguageOverride = "en"
        XCTAssertEqual(NeonText.tray(stale), "Neon: fake-shop, 22% of transfer left · Stale data")
        XCTAssertEqual(NeonText.summary("fake-shop", .transfer, 22, stale: true),
                       "Neon · fake-shop has the least left: 22% of transfer · Stale data")
        XCTAssertEqual(NeonText.problem(.rateLimited, connected: false),
                       "Neon asked Cala to wait. Try connecting again later.")
        appLanguageOverride = "es"
        XCTAssertEqual(NeonText.tray(stale), "Neon: fake-shop, queda 22% de transferencia · Datos vencidos")
        XCTAssertEqual(NeonText.summary("fake-shop", .transfer, 22, stale: false),
                       "Neon · fake-shop es el que menos tiene: queda 22% de transferencia")
        XCTAssertEqual(NeonText.problem(.rateLimited, connected: false),
                       "Neon pidió esperar. Vuelve a intentar conectar más tarde.")
        XCTAssertEqual(NeonText.problem(.rateLimited), "Neon pidió esperar. Cala lo intentará más tarde.")
    }

    @MainActor
    func testNotificationCopyForBothMetricsAndLanguages() throws {
        let saved = appLanguageOverride
        defer { appLanguageOverride = saved }
        let formatter = ISO8601DateFormatter()
        let cycleEnd = try XCTUnwrap(formatter.date(from: "2030-01-31T19:00:00Z"))
        let runOut = try XCTUnwrap(formatter.date(from: "2030-01-24T14:30:00Z"))
        func alert(_ level: NeonQuota.Level, metric: NeonQuota.Metric = .transfer, used: Double) -> NeonQuota.Alert {
            .init(key: "fixture|\(metric.rawValue)", projectName: "fake-shop", metric: metric, level: level, used: used,
                  limit: metric == .transfer ? 5_000_000_000 : 360_000, leftPercent: level == .limit ? 0 : 22,
                  cycleEnd: cycleEnd, runOut: level == .pace ? runOut : nil)
        }
        appLanguageOverride = "en"
        let pace = try XCTUnwrap(NeonQuotaNotifier.message(for: alert(.pace, used: 1_500_000_000), timeZone: utc))
        XCTAssertEqual(pace.title, "fake-shop may run out of Neon transfer")
        XCTAssertEqual(pace.body, "1.5 of 5 GB used. At this pace it runs out on Jan 24, before the Jan 31 reset.")
        let warning = try XCTUnwrap(NeonQuotaNotifier.message(for: alert(.warning, used: 3_900_000_000), timeZone: utc))
        XCTAssertEqual(warning.title, "fake-shop: 22% of Neon transfer left")
        XCTAssertEqual(warning.body, "1.1 GB left until Jan 31.")
        let limit = try XCTUnwrap(NeonQuotaNotifier.message(for: alert(.limit, used: 5_000_000_000), timeZone: utc))
        XCTAssertEqual(limit.title, "fake-shop reached its Neon transfer limit")
        XCTAssertEqual(limit.body, "Neon may suspend it until Jan 31, 7:00 PM.")

        appLanguageOverride = "es"
        let spanishPace = try XCTUnwrap(NeonQuotaNotifier.message(for: alert(.pace, metric: .compute, used: 54_000), timeZone: utc))
        XCTAssertEqual(spanishPace.title, "fake-shop puede agotar el cómputo de Neon")
        XCTAssertEqual(spanishPace.body, "15 de 100 CU-h usadas. A este ritmo se agota el 24 ene, antes del reinicio del 31 ene.")
        let spanishWarning = try XCTUnwrap(NeonQuotaNotifier.message(for: alert(.warning, used: 3_900_000_000), timeZone: utc))
        XCTAssertEqual(spanishWarning.title, "fake-shop: queda 22% de transferencia de Neon")
        XCTAssertEqual(spanishWarning.body, "1,1 GB libres hasta el 31 ene.")
        let spanishLimit = try XCTUnwrap(NeonQuotaNotifier.message(for: alert(.limit, used: 5_000_000_000), timeZone: utc))
        XCTAssertEqual(spanishLimit.title, "fake-shop alcanzó el límite de transferencia de Neon")
        XCTAssertEqual(spanishLimit.body, "Neon puede suspenderlo hasta el 31 ene, 19:00.")
        XCTAssertNil(NeonQuotaNotifier.message(for: alert(.ok, used: 0), timeZone: utc))
    }
}

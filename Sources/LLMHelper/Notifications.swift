import Foundation
import UserNotifications

/// Notifications macOS intelligentes (80 %, 95 %, reset effectué, reset imminent non utilisé, panne API, nouveautés modèles).
@MainActor
final class QuotaNotifier {
    static let shared = QuotaNotifier()

    private let defaultsKey = "notifications.enabled"
    private var sentMilestones: Set<String> = []
    private var lastPercent: [String: Double] = [:]
    private var lastHealth: [Provider: ProviderHealth.State] = [:]
    private var requestedAuth = false

    var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: defaultsKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: defaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
            if newValue { requestPermissionIfNeeded() }
        }
    }

    private var hasAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    func requestPermissionIfNeeded() {
        guard hasAppBundle, isEnabled, !requestedAuth else { return }
        requestedAuth = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func observe(provider: Provider, limits: ProviderLimits, accountLabel: String? = nil) {
        guard hasAppBundle, isEnabled else { return }
        requestPermissionIfNeeded()
        let settings = AppSettings.shared
        let now = Date()
        let prefix = accountLabel.map { "\(provider.shortName) (\($0))" } ?? provider.shortName

        for w in limits.windows {
            let winKey = "\(provider.rawValue)|\(accountLabel ?? "")|\(w.label)"
            let pct = w.effectivePercent(now: now)
            let prev = lastPercent[winKey]
            lastPercent[winKey] = pct

            let resetStamp = w.resetsAt.map { Int($0.timeIntervalSince1970 / 600) } ?? 0

            // Alerte « quota hebdo non utilisé avant reset imminent » (< 18 h et > 50 % restants)
            if settings.alertOnUnusedReset, let r = w.resetsAt,
               w.label.lowercased().contains("semaine") || w.label.lowercased().contains("week") {
                let leftSec = r.timeIntervalSince(now)
                if leftSec > 1800 && leftSec < 18 * 3600 && pct < 50 {
                    let id = "\(winKey)|unused|\(resetStamp)"
                    if !sentMilestones.contains(id) {
                        sentMilestones.insert(id)
                        send(title: "\(prefix) · Quota à profiter",
                             body: "Il te reste \(Int((100 - pct).rounded())) % sur \(w.label) — reset dans \(Fmt.countdown(to: r)).")
                    }
                }
            }

            guard let prev else { continue }

            // 1) Réinitialisation après un usage >= 50 %
            if settings.alertOnReset, prev >= 50, pct <= 5 {
                let id = "\(winKey)|reset|\(resetStamp)"
                if !sentMilestones.contains(id) {
                    sentMilestones.insert(id)
                    send(title: "\(prefix) · Quota réinitialisé",
                         body: "\(w.label) est de nouveau disponible (0 % utilisé).")
                }
                continue
            }

            // 2) Seuil critique 95 %
            if settings.alertAt95, prev < 95, pct >= 95 {
                let id = "\(winKey)|95|\(resetStamp)"
                if !sentMilestones.contains(id) {
                    sentMilestones.insert(id)
                    let reset = w.resetsAt.map { " · reset dans \(Fmt.countdown(to: $0))" } ?? ""
                    send(title: "\(prefix) · Quota presque atteint (\(Int(pct.rounded())) %)",
                         body: "\(w.label)\(reset)")
                }
            } else if settings.alertAt80, prev < 80, pct >= 80 {
                let id = "\(winKey)|80|\(resetStamp)"
                if !sentMilestones.contains(id) {
                    sentMilestones.insert(id)
                    let reset = w.resetsAt.map { " · reset dans \(Fmt.countdown(to: $0))" } ?? ""
                    send(title: "\(prefix) · Quota à \(Int(pct.rounded())) %",
                         body: "\(w.label)\(reset)")
                }
            }
        }
    }

    func observeHealth(_ map: [Provider: ProviderHealth]) {
        guard hasAppBundle, isEnabled, AppSettings.shared.alertOnOutage else { return }
        requestPermissionIfNeeded()
        for (p, h) in map {
            let prev = lastHealth[p]
            lastHealth[p] = h.state
            if (prev == nil || prev == .operational) && h.state != .operational {
                send(title: "\(p.shortName) · Incident API détecté",
                     body: h.summary.isEmpty ? "Service perturbé." : h.summary)
            }
        }
    }

    func sendInfo(title: String, body: String) {
        guard hasAppBundle, isEnabled else { return }
        requestPermissionIfNeeded()
        send(title: title, body: body)
    }

    private func send(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { _ in }
    }
}

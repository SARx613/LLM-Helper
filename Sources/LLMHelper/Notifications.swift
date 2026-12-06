import Foundation
import UserNotifications

/// Notifications macOS discrètes pour les quotas (80 %, 95 %, et réinitialisation d'une fenêtre).
@MainActor
final class QuotaNotifier {
    static let shared = QuotaNotifier()

    private let defaultsKey = "notifications.enabled"
    private var sentMilestones: Set<String> = []
    private var lastPercent: [String: Double] = [:]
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

    func observe(provider: Provider, limits: ProviderLimits) {
        guard hasAppBundle, isEnabled else { return }
        requestPermissionIfNeeded()

        for w in limits.windows {
            let winKey = "\(provider.rawValue)|\(w.label)"
            let pct = w.effectivePercent()
            let prev = lastPercent[winKey]
            lastPercent[winKey] = pct

            // Ne pas notifier au premier relevé de démarrage (prev == nil)
            guard let prev else { continue }

            let resetStamp = w.resetsAt.map { Int($0.timeIntervalSince1970 / 600) } ?? 0

            // 1) Réinitialisation après un usage >= 50 %
            if prev >= 50, pct <= 5 {
                let id = "\(winKey)|reset|\(resetStamp)"
                if !sentMilestones.contains(id) {
                    sentMilestones.insert(id)
                    send(title: "\(provider.shortName) · Quota réinitialisé",
                         body: "\(w.label) est de nouveau disponible (0 % utilisé).")
                }
                continue
            }

            // 2) Seuil critique 95 %
            if prev < 95, pct >= 95 {
                let id = "\(winKey)|95|\(resetStamp)"
                if !sentMilestones.contains(id) {
                    sentMilestones.insert(id)
                    let reset = w.resetsAt.map { " · reset dans \(Fmt.countdown(to: $0))" } ?? ""
                    send(title: "\(provider.shortName) · Quota presque atteint (\(Int(pct.rounded())) %)",
                         body: "\(w.label)\(reset)")
                }
            } else if prev < 80, pct >= 80 {
                // 3) Seuil d'alerte 80 %
                let id = "\(winKey)|80|\(resetStamp)"
                if !sentMilestones.contains(id) {
                    sentMilestones.insert(id)
                    let reset = w.resetsAt.map { " · reset dans \(Fmt.countdown(to: $0))" } ?? ""
                    send(title: "\(provider.shortName) · Quota à \(Int(pct.rounded())) %",
                         body: "\(w.label)\(reset)")
                }
            }
        }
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

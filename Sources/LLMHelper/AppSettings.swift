import Foundation
import SwiftUI

enum MenuBarSelectionMode: String, Codable, CaseIterable, Identifiable {
    case autoUrgent
    case pinned

    var id: String { rawValue }
    var title: String {
        self == .autoUrgent ? "Automatique (plus proches de la limite)" : "Comptes épinglés"
    }
}

/// Préférences globales de l'application (persistées dans UserDefaults).
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var menuBarMaxAccounts: Int {
        didSet { defaults.set(menuBarMaxAccounts, forKey: "mb.maxAccounts") } // 0 = auto, 1..4, 99 = tous
    }
    @Published var menuBarSelectionMode: MenuBarSelectionMode {
        didSet { defaults.set(menuBarSelectionMode.rawValue, forKey: "mb.selectionMode") }
    }
    @Published var pinnedAccountIds: [String] {
        didSet { defaults.set(pinnedAccountIds, forKey: "mb.pinnedIds") }
    }
    @Published var showRemainingPercent: Bool {
        didSet { defaults.set(showRemainingPercent, forKey: "ui.showRemaining") }
    }
    @Published var privacyMode: Bool {
        didSet { defaults.set(privacyMode, forKey: "ui.privacyMode") }
    }
    @Published var monthlyBudgetUSD: Double {
        didSet { defaults.set(monthlyBudgetUSD, forKey: "budget.monthlyUSD") }
    }
    @Published var alertAt80: Bool {
        didSet { defaults.set(alertAt80, forKey: "alerts.at80") }
    }
    @Published var alertAt95: Bool {
        didSet { defaults.set(alertAt95, forKey: "alerts.at95") }
    }
    @Published var alertOnReset: Bool {
        didSet { defaults.set(alertOnReset, forKey: "alerts.onReset") }
    }
    @Published var alertOnUnusedReset: Bool {
        didSet { defaults.set(alertOnUnusedReset, forKey: "alerts.onUnusedReset") }
    }
    @Published var alertOnOutage: Bool {
        didSet { defaults.set(alertOnOutage, forKey: "alerts.onOutage") }
    }
    @Published var alertOnNewModel: Bool {
        didSet { defaults.set(alertOnNewModel, forKey: "alerts.onNewModel") }
    }
    @Published var showDesktopWidget: Bool {
        didSet { defaults.set(showDesktopWidget, forKey: "widget.desktopEnabled") }
    }
    @Published var globalHotKeyEnabled: Bool {
        didSet { defaults.set(globalHotKeyEnabled, forKey: "hotkey.enabled") }
    }
    @Published var claudePlanPrice: Double {
        didSet { defaults.set(claudePlanPrice, forKey: "plan.claudeUSD") }
    }
    @Published var geminiPlanPrice: Double {
        didSet { defaults.set(geminiPlanPrice, forKey: "plan.geminiUSD") }
    }
    @Published var openaiPlanPrice: Double {
        didSet { defaults.set(openaiPlanPrice, forKey: "plan.openaiUSD") }
    }
    @Published var lastSeenNewsCount: Int {
        didSet { defaults.set(lastSeenNewsCount, forKey: "news.lastSeenCount") }
    }

    private let defaults = UserDefaults.standard

    init() {
        let d = UserDefaults.standard
        menuBarMaxAccounts = d.object(forKey: "mb.maxAccounts") as? Int ?? 0
        menuBarSelectionMode = MenuBarSelectionMode(rawValue: d.string(forKey: "mb.selectionMode") ?? "") ?? .autoUrgent
        pinnedAccountIds = d.stringArray(forKey: "mb.pinnedIds") ?? []
        showRemainingPercent = d.bool(forKey: "ui.showRemaining")
        privacyMode = d.bool(forKey: "ui.privacyMode")
        monthlyBudgetUSD = d.object(forKey: "budget.monthlyUSD") as? Double ?? 0
        alertAt80 = d.object(forKey: "alerts.at80") as? Bool ?? true
        alertAt95 = d.object(forKey: "alerts.at95") as? Bool ?? true
        alertOnReset = d.object(forKey: "alerts.onReset") as? Bool ?? true
        alertOnUnusedReset = d.object(forKey: "alerts.onUnusedReset") as? Bool ?? true
        alertOnOutage = d.object(forKey: "alerts.onOutage") as? Bool ?? true
        alertOnNewModel = d.object(forKey: "alerts.onNewModel") as? Bool ?? true
        showDesktopWidget = d.bool(forKey: "widget.desktopEnabled")
        globalHotKeyEnabled = d.object(forKey: "hotkey.enabled") as? Bool ?? true
        claudePlanPrice = d.object(forKey: "plan.claudeUSD") as? Double ?? 20
        geminiPlanPrice = d.object(forKey: "plan.geminiUSD") as? Double ?? 20
        openaiPlanPrice = d.object(forKey: "plan.openaiUSD") as? Double ?? 20
        lastSeenNewsCount = d.integer(forKey: "news.lastSeenCount")
    }

    func planPrice(for provider: Provider) -> Double {
        switch provider {
        case .claude: return claudePlanPrice
        case .gemini: return geminiPlanPrice
        case .openai: return openaiPlanPrice
        case .mistral, .openrouter: return 0
        }
    }

    func isPinned(_ id: String) -> Bool { pinnedAccountIds.contains(id) }

    func togglePinned(_ id: String) {
        if let idx = pinnedAccountIds.firstIndex(of: id) {
            pinnedAccountIds.remove(at: idx)
        } else {
            pinnedAccountIds.append(id)
        }
    }

    /// Masque un libellé de compte / email en mode confidentialité.
    func maskLabel(_ text: String) -> String {
        guard privacyMode else { return text }
        if text.contains("@") {
            let parts = text.split(separator: "@")
            let name = parts.first.map { String($0.prefix(1)) + "•••" } ?? "•••"
            return "\(name)@•••"
        }
        return String(text.prefix(1)) + "••••"
    }

    /// Masque un montant en $ en mode confidentialité.
    func maskCost(_ formatted: String) -> String {
        privacyMode ? "$••" : formatted
    }
}

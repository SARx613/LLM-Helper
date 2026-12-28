import SwiftUI

enum Provider: String, CaseIterable, Codable, Identifiable {
    case claude, openai, gemini, mistral, openrouter

    var id: String { rawValue }

    var name: String {
        switch self {
        case .claude: return "Claude"
        case .openai: return "ChatGPT · Codex"
        case .gemini: return "Gemini"
        case .mistral: return "Mistral"
        case .openrouter: return "OpenRouter"
        }
    }

    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .openai: return "ChatGPT"
        case .gemini: return "Gemini"
        case .mistral: return "Mistral"
        case .openrouter: return "OpenRouter"
        }
    }

    var color: Color {
        switch self {
        case .claude: return Color(red: 0.85, green: 0.47, blue: 0.34)
        case .openai: return Color(red: 0.06, green: 0.64, blue: 0.50)
        case .gemini: return Color(red: 0.26, green: 0.52, blue: 0.96)
        case .mistral: return Color(red: 0.96, green: 0.72, blue: 0.10)
        case .openrouter: return Color(red: 0.58, green: 0.38, blue: 0.95)
        }
    }

    var symbol: String {
        switch self {
        case .claude: return "asterisk"
        case .openai: return "hexagon"
        case .gemini: return "sparkle"
        case .mistral: return "wind"
        case .openrouter: return "arrow.triangle.branch"
        }
    }

    /// Modèle de repli pour les conversations web qui n'indiquent pas le modèle.
    var defaultWebModel: String {
        switch self {
        case .claude: return "claude-sonnet-5-5"
        case .openai: return "gpt-5.4"
        case .gemini: return "gemini-4-neon"
        case .mistral: return "mistral-large-latest"
        case .openrouter: return "openai/gpt-5.4"
        }
    }
}

enum Source: String, Codable {
    case cli    // Claude Code, Codex, Gemini CLI…
    case web    // conversations dans le navigateur (estimées)
    case ide    // éditeurs IA (Antigravity…) : usage réel lu en local
    case remote // usage distant / en ligne déduit du quota % (Claude Code Web, mobile…)
}

struct UsageEvent: Codable {
    var key: String
    var ts: Date
    var provider: Provider
    var source: Source
    var model: String
    var input: Int
    var output: Int
    var cacheRead: Int
    var cacheWrite: Int      // écriture de cache 5 min
    var cacheWrite1h: Int
    var conv: String?        // web uniquement
    var ctx: Int?            // web uniquement : contexte cumulé après cet échange
    var inferredCost: Double? = nil   // remote uniquement : coût déduit du delta de quota %
    var project: String? = nil        // dossier / nom du projet (CLI / IDE)

    var totalTokens: Int { input + output + cacheRead + cacheWrite + cacheWrite1h }
}

struct Totals {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0

    var all: Int { input + output + cacheRead + cacheWrite }

    mutating func add(_ e: UsageEvent) {
        input += e.input
        output += e.output
        cacheRead += e.cacheRead
        cacheWrite += e.cacheWrite + e.cacheWrite1h
    }
}

struct LimitBreakdownRow: Codable, Identifiable {
    var key: String
    var label: String
    var percent: Double           // part du total consommé (0-100)
    var percentOfLimit: Double?   // % du quota total (ex. 24 %)
    var id: String { key }
}

struct QuotaCreditInfo: Codable {
    var label: String             // ex. « Crédits extra », « Solde OpenRouter »
    var detail: String            // ex. « $12.50 / $50 » ou « 500 AI credits »
    var isAvailable: Bool = true
    var isLegacyHint: Bool = false // true pour les compteurs statiques Codeium (affichés seulement en détail)
}

struct LimitWindow: Codable, Identifiable {
    var label: String
    var usedPercent: Double
    var resetsAt: Date?
    var group: String? = nil     // ex. « Gemini », « Claude & GPT » (Antigravity)

    var id: String { (group ?? "") + "|" + label }

    func effectivePercent(now: Date = Date()) -> Double {
        if let r = resetsAt, r < now { return 0 }   // fenêtre déjà réinitialisée
        return min(max(usedPercent, 0), 100)
    }

    func remainingPercent(now: Date = Date()) -> Double {
        max(0, 100 - effectivePercent(now: now))
    }

    /// Durée théorique de la fenêtre pour le calcul du rythme (pace).
    var windowDuration: TimeInterval? {
        let l = label.lowercased()
        if l.contains("5 h") || l.contains("5h") { return 5 * 3600 }
        if l.contains("semaine") || l.contains("week") || l.contains("7 j") || l.contains("7j") { return 7 * 86400 }
        if l.contains("mois") || l.contains("month") { return 30 * 86400 }
        return nil
    }

    /// Pourcentage théorique si l'usage était parfaitement linéaire (0-100), sinon nil.
    func elapsedPercent(now: Date = Date()) -> Double? {
        guard let r = resetsAt, r > now, let dur = windowDuration else { return nil }
        let start = r.addingTimeInterval(-dur)
        let elapsed = now.timeIntervalSince(start)
        guard elapsed > 60 else { return nil }
        return min(max((elapsed / dur) * 100, 0), 100)
    }
}

struct ProviderLimits: Codable {
    var windows: [LimitWindow]
    var plan: String?
    var updated: Date
    var source: String
    var accountLabel: String? = nil
    var breakdown: [LimitBreakdownRow]? = nil
    var credits: QuotaCreditInfo? = nil
    var resetSummary: String? = nil
}

struct AccountLimitsSnapshot: Codable, Identifiable {
    var id: String
    var label: String
    var limits: ProviderLimits
    var isLocalAuto: Bool = false
    var provider: Provider? = nil
}

enum Period: String, CaseIterable, Identifiable {
    case today, yesterday, week, month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "Aujourd'hui"
        case .yesterday: return "Hier"
        case .week: return "7 jours"
        case .month: return "30 jours"
        }
    }

    func range(now: Date = Date()) -> (Date, Date) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        switch self {
        case .today: return (today, now.addingTimeInterval(3600))
        case .yesterday: return (cal.date(byAdding: .day, value: -1, to: today)!, today)
        case .week: return (cal.date(byAdding: .day, value: -6, to: today)!, now.addingTimeInterval(3600))
        case .month: return (cal.date(byAdding: .day, value: -29, to: today)!, now.addingTimeInterval(3600))
        }
    }
}

struct ModelStat: Identifiable {
    var id: String { provider.rawValue + model }
    let provider: Provider
    let model: String
    var totals = Totals()
    var cost = 0.0
}

struct ProjectStat: Identifiable {
    var id: String { name }
    let name: String
    var tokens: Int = 0
    var cost: Double = 0
    var providers: Set<Provider> = []
}

struct ProviderSummary {
    var totals = Totals()
    var cost = 0.0
    var cliCost = 0.0
    var webCost = 0.0
    var remoteCost = 0.0
    var cliTokens = 0
    var webTokens = 0
    var remoteTokens = 0
    var cacheSavings = 0.0
    var models: [ModelStat] = []
    var last: Date?

    var cacheHitRate: Double {
        let denom = totals.input + totals.cacheRead + totals.cacheWrite
        guard denom > 0 else { return 0 }
        return Double(totals.cacheRead) / Double(denom) * 100
    }
}

struct Summary {
    var providers: [Provider: ProviderSummary] = [:]
    var projects: [ProjectStat] = []
    var total: Double { providers.values.reduce(0) { $0 + $1.cost } }
    var totalTokens: Int { providers.values.reduce(0) { $0 + $1.totals.all } }
    var totalCacheSavings: Double { providers.values.reduce(0) { $0 + $1.cacheSavings } }
    var aggregateTotals: Totals {
        var t = Totals()
        for ps in providers.values {
            t.input += ps.totals.input
            t.output += ps.totals.output
            t.cacheRead += ps.totals.cacheRead
            t.cacheWrite += ps.totals.cacheWrite
        }
        return t
    }
}

struct ChartBucket: Identifiable {
    let id: String
    let label: String       // affiché au survol : « 14 h », « 27 déc. », « déc. 2026 »
    let cost: Double
    let tokens: Int
}

struct DayCost: Identifiable {
    let day: Date
    let cost: Double
    let tokens: Int
    var id: Date { day }
}

struct Snapshot {
    var summaries: [Period: Summary] = [:]
    var hourlyToday: [Provider: [ChartBucket]] = [:]
    var hourlyYesterday: [Provider: [ChartBucket]] = [:]
    var daily: [Provider: [DayCost]] = [:]
    var monthly: [Provider: [ChartBucket]] = [:]
    var monthlyAllTotal: [Provider: (cost: Double, tokens: Int)] = [:]
    var thisMonthCost: Double = 0
    static let empty = Snapshot()
}

enum AppPaths {
    static let support: URL = {
        if let o = ProcessInfo.processInfo.environment["LLMH_SUPPORT_DIR"] {   // tests : dossier de données isolé
            let u = URL(fileURLWithPath: o, isDirectory: true)
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("LLM Helper", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static var webEvents: URL { support.appendingPathComponent("web-events.jsonl") }
    static var remoteEvents: URL { support.appendingPathComponent("remote-events.jsonl") }
    static var scanCache: URL { support.appendingPathComponent("scan-cache.json") }
    static var limitsFile: URL { support.appendingPathComponent("limits.json") }
    static var accountsLimitsFile: URL { support.appendingPathComponent("accounts-limits.json") }
    static var accountsFile: URL { support.appendingPathComponent("accounts.json") }
    static var claudeAccountsFile: URL { support.appendingPathComponent("claude-accounts.json") }
    static var calibrationFile: URL { support.appendingPathComponent("calibration.json") }
    static var litellm: URL { support.appendingPathComponent("litellm.json") }
    static var newsFile: URL { support.appendingPathComponent("news.json") }
    static var extensionDir: URL { support.appendingPathComponent("extension", isDirectory: true) }
}

enum Fmt {
    static func tokens(_ n: Int) -> String {
        let d = Double(n)
        switch d {
        case 1e9...: return String(format: "%.2f Md", d / 1e9)
        case 1e6...: return String(format: d >= 1e8 ? "%.0f M" : "%.1f M", d / 1e6)
        case 1e3...: return String(format: d >= 1e5 ? "%.0f k" : "%.1f k", d / 1e3)
        default: return "\(n)"
        }
    }

    static func cost(_ v: Double) -> String {
        if v >= 100 { return String(format: "$%.0f", v) }
        if v > 0 { return String(format: "$%.2f", v) }
        return "$0"
    }

    /// Version compacte pour la barre de menus.
    static func barCost(_ v: Double) -> String {
        if v >= 10 { return String(format: "$%.0f", v) }
        if v >= 1 { return String(format: "$%.1f", v) }
        if v >= 0.005 { return String(format: "$%.2f", v) }
        return "$0"
    }

    static func countdown(to date: Date, now: Date = Date()) -> String {
        let s = Int(date.timeIntervalSince(now))
        if s <= 0 { return "maintenant" }
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d) j \(h) h" }
        if h > 0 { return "\(h) h \(String(format: "%02d", m))" }
        return "\(max(m, 1)) min"
    }

    static func resetClock(_ date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = cal.isDate(date, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: date)
    }

    static func clock(_ seconds: Int) -> String {
        let s = max(seconds, 0)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%02d:%02d", m, sec)
    }

    static func ago(_ date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 5 { return "à l'instant" }
        if s < 60 { return "il y a \(s) s" }
        if s < 3600 { return "il y a \(s / 60) min" }
        if s < 86400 { return "il y a \(s / 3600) h" }
        return "il y a \(s / 86400) j"
    }
}

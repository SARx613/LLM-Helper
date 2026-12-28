import Foundation

// MARK: - Comptes Claude multiples (cookies stockés localement en 0600)

struct SavedClaudeAccount: Codable, Identifiable {
    var id: String
    var label: String
    var cookie: String
}

enum ClaudeCookieStore {
    static var fileURL: URL { AppPaths.support.appendingPathComponent("claude-cookie.txt") }
    static var accountsURL: URL { AppPaths.claudeAccountsFile }

    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        if s.lowercased().hasPrefix("cookie:") {
            s = String(s.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        if s.lowercased().hasPrefix("sessionkey:") {
            s = String(s.dropFirst(11)).trimmingCharacters(in: .whitespaces)
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !s.isEmpty else { return "" }
        if !s.contains("=") { return "sessionKey=\(s)" }
        return s
    }

    static func loadAccounts() -> [SavedClaudeAccount] {
        if let data = try? Data(contentsOf: accountsURL),
           let arr = try? JSONDecoder().decode([SavedClaudeAccount].self, from: data) {
            return arr.filter { !normalize($0.cookie).isEmpty }
        }
        // Migration transparente de l'ancien claude-cookie.txt unique
        if let legacy = loadLegacy() {
            let acc = [SavedClaudeAccount(id: "claude-default", label: "Compte Claude", cookie: legacy)]
            saveAccounts(acc)
            return acc
        }
        return []
    }

    static func saveAccounts(_ accounts: [SavedClaudeAccount]) {
        if let data = try? JSONEncoder().encode(accounts) {
            try? data.write(to: accountsURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: accountsURL.path)
        }
        if let first = accounts.first {
            try? Data(first.cookie.utf8).write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } else {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    @discardableResult
    static func upsertAccount(id: String? = nil, label: String, rawCookie: String) -> SavedClaudeAccount? {
        let norm = normalize(rawCookie)
        guard !norm.isEmpty else { return nil }
        var accounts = loadAccounts()
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? "Compte \(accounts.count + 1)" : cleanLabel
        if let id, let idx = accounts.firstIndex(where: { $0.id == id }) {
            accounts[idx].label = finalLabel
            accounts[idx].cookie = norm
            saveAccounts(accounts)
            return accounts[idx]
        }
        let acc = SavedClaudeAccount(id: "cc:\(UUID().uuidString.prefix(8))", label: finalLabel, cookie: norm)
        accounts.append(acc)
        saveAccounts(accounts)
        return acc
    }

    static func removeAccount(id: String) {
        var accounts = loadAccounts()
        accounts.removeAll { $0.id == id }
        saveAccounts(accounts)
    }

    private static func loadLegacy() -> String? {
        guard let data = try? Data(contentsOf: fileURL),
              let s = String(data: data, encoding: .utf8) else { return nil }
        let norm = normalize(s)
        return norm.isEmpty ? nil : norm
    }

    static func load() -> String? {
        loadAccounts().first?.cookie ?? loadLegacy()
    }

    static var isConfigured: Bool { !loadAccounts().isEmpty }

    static func save(_ raw: String) {
        let norm = normalize(raw)
        if norm.isEmpty {
            clear()
            return
        }
        upsertAccount(id: loadAccounts().first?.id, label: loadAccounts().first?.label ?? "Compte Claude", rawCookie: norm)
    }

    static func clear() {
        saveAccounts([])
    }
}

enum ClaudeCookieError: LocalizedError {
    case missingCookie
    case unauthorized
    case network(String)
    case noOrganization
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .missingCookie: return "Aucun cookie enregistré."
        case .unauthorized: return "Cookie expiré ou invalide (HTTP 401/403). Recopie-le depuis claude.ai."
        case .network(let msg): return "Erreur réseau : \(msg)"
        case .noOrganization: return "Aucune organisation Claude trouvée pour ce cookie."
        case .invalidResponse: return "Réponse inattendue de claude.ai."
        }
    }
}

/// Parse la réponse JSON commune à `claude.ai/api/organizations/<uuid>/usage` et `api.anthropic.com/api/oauth/usage`.
func parseClaudeUsageJSON(_ data: Data, plan: String?, source: String, accountLabel: String? = nil) -> ProviderLimits? {
    guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var windows: [LimitWindow] = []
    func add(_ key: String, _ label: String) {
        guard let obj = j[key] as? [String: Any] else { return }
        let util = (obj["utilization_precise"] as? NSNumber)?.doubleValue
            ?? (obj["utilization"] as? NSNumber)?.doubleValue
        guard let util else { return }
        let reset = (obj["resets_at"] as? String).flatMap { parseISODate($0) }
        windows.append(LimitWindow(label: label, usedPercent: util, resetsAt: reset))
    }
    add("five_hour", "Session 5 h")
    add("seven_day", "Semaine")
    add("seven_day_opus", "Opus · semaine")
    add("seven_day_sonnet", "Sonnet · semaine")
    add("seven_day_cowork", "Cowork · semaine")
    add("seven_day_oauth_apps", "Apps · semaine")

    // Répartition hebdomadaire (Claude Code / Chats / Cowork…)
    var breakdown: [LimitBreakdownRow]?
    if let bd = j["seven_day_breakdown"] as? [String: Any],
       let rows = bd["rows"] as? [[String: Any]] {
        let parsed = rows.compactMap { r -> LimitBreakdownRow? in
            guard let key = r["key"] as? String,
                  let name = r["display_name"] as? String,
                  let pct = (r["percent"] as? NSNumber)?.doubleValue,
                  pct > 0 else { return nil }
            let ofLimit = (r["percent_of_limit"] as? NSNumber)?.doubleValue
            return LimitBreakdownRow(key: key, label: name, percent: pct, percentOfLimit: ofLimit)
        }
        if !parsed.isEmpty { breakdown = parsed }
    }

    // Crédits extra / spend / promo credits
    var credits: QuotaCreditInfo?
    if let spend = j["spend"] as? [String: Any] {
        let enabled = (spend["enabled"] as? Bool) ?? false
        let usedObj = spend["used"] as? [String: Any]
        let usedMinor = (usedObj?["amount_minor"] as? NSNumber)?.doubleValue ?? 0
        let exp = (usedObj?["exponent"] as? NSNumber)?.intValue ?? 2
        let used = usedMinor / pow(10.0, Double(exp))
        let limit = (spend["limit"] as? NSNumber)?.doubleValue
        let bal = (spend["balance"] as? NSNumber)?.doubleValue
        if enabled || used > 0 || (bal ?? 0) > 0 {
            var parts: [String] = []
            if let limit, limit > 0 { parts.append(String(format: "$%.2f / $%.0f", used, limit)) }
            else if used > 0 { parts.append(String(format: "$%.2f utilisés", used)) }
            if let bal, bal > 0 { parts.append(String(format: "solde $%.2f", bal)) }
            credits = QuotaCreditInfo(label: "Crédits extra", detail: parts.isEmpty ? "Activés" : parts.joined(separator: " · "), isAvailable: true)
        }
    }
    if credits == nil, let ex = j["extra_usage"] as? [String: Any], (ex["is_enabled"] as? Bool) == true {
        let used = (ex["used_credits"] as? NSNumber)?.doubleValue ?? 0
        let limit = (ex["monthly_limit"] as? NSNumber)?.doubleValue
        let detail = limit.map { String(format: "$%.2f / $%.0f", used / 100.0, $0 / 100.0) } ?? "Activés"
        credits = QuotaCreditInfo(label: "Crédits extra", detail: detail, isAvailable: true)
    }
    if let promo = j["promo_credits"] as? [String: Any], let amt = (promo["amount"] as? NSNumber)?.doubleValue, amt > 0 {
        let extra = String(format: "Promo $%.2f", amt)
        credits = QuotaCreditInfo(label: credits?.label ?? "Crédits promo",
                                  detail: credits.map { "\($0.detail) · \(extra)" } ?? extra,
                                  isAvailable: true)
    }

    guard !windows.isEmpty else { return nil }
    return ProviderLimits(
        windows: windows,
        plan: plan,
        updated: Date(),
        source: source,
        accountLabel: accountLabel,
        breakdown: breakdown,
        credits: credits,
        resetSummary: nil
    )
}

/// Lit directement les quotas Claude (5 h / 7 j) via le jeton OAuth auto-renouvelé de Claude Code
/// (trousseau macOS « Claude Code-credentials » ou `~/.claude/.credentials.json`).
actor ClaudeOAuthReader {
    private struct Credentials {
        let accessToken: String
        let expiresAt: Date?
        let plan: String?
    }

    private var cached: Credentials?
    private var backoffUntil: Date = .distantPast
    private var lastFetch: Date = .distantPast
    private static let autoMinInterval: TimeInterval = 300   // 5 min entre deux polls auto (évite HTTP 429)
    private static let manualMinInterval: TimeInterval = 15  // anti-spam sur le bouton Actualiser

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    func fetchLimits(force: Bool = false) async -> ProviderLimits? {
        let now = Date()
        if now < backoffUntil { return nil }
        let minInterval = force ? Self.manualMinInterval : Self.autoMinInterval
        if now.timeIntervalSince(lastFetch) < minInterval { return nil }

        guard var creds = loadCredentials(forceReload: force) else { return nil }
        if let exp = creds.expiresAt, exp <= now {
            cached = nil
            guard let reloaded = loadCredentials(forceReload: true),
                  reloaded.expiresAt == nil || reloaded.expiresAt! > now else { return nil }
            creds = reloaded
        }

        lastFetch = now
        let first = await requestUsage(creds: creds)
        switch first {
        case .ok(let limits):
            return limits
        case .unauthorized:
            cached = nil
            guard let refreshed = loadCredentials(forceReload: true),
                  refreshed.accessToken != creds.accessToken else { return nil }
            creds = refreshed
            if case .ok(let limits) = await requestUsage(creds: creds) {
                return limits
            }
            return nil
        case .rateLimited(let retryAfter):
            let delay = min(max(retryAfter ?? 300, 120), 3600)
            backoffUntil = Date().addingTimeInterval(delay)
            return nil
        case .failed:
            return nil
        }
    }

    private enum FetchOutcome {
        case ok(ProviderLimits)
        case unauthorized
        case rateLimited(TimeInterval?)
        case failed
    }

    private func requestUsage(creds: Credentials) async -> FetchOutcome {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else { return .failed }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("claude-code/2.0", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return .failed }

        if http.statusCode == 401 || http.statusCode == 403 { return .unauthorized }
        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            return .rateLimited(retryAfter)
        }
        guard (200..<300).contains(http.statusCode) else { return .failed }
        guard let limits = parseClaudeUsageJSON(data, plan: creds.plan, source: "oauth", accountLabel: "Claude Code") else { return .failed }
        return .ok(limits)
    }

    private func loadCredentials(forceReload: Bool) -> Credentials? {
        if !forceReload, let c = cached {
            if let exp = c.expiresAt, exp.timeIntervalSinceNow > 60 { return c }
            if c.expiresAt == nil { return c }
        }
        let raw = readKeychainRaw() ?? readFileRaw()
        guard let raw, let creds = parseCredentials(raw) else {
            cached = nil
            return nil
        }
        cached = creds
        return creds
    }

    private func readKeychainRaw() -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        proc.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do { try proc.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, !data.isEmpty else { return nil }
        return data
    }

    private func readFileRaw() -> Data? {
        let path = ("~/.claude/.credentials.json" as NSString).expandingTildeInPath
        return FileManager.default.contents(atPath: path)
    }

    private func parseCredentials(_ data: Data) -> Credentials? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }

        var expiresAt: Date?
        if let expMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue, expMs > 0 {
            let secs = expMs > 1e12 ? expMs / 1000.0 : expMs
            expiresAt = Date(timeIntervalSince1970: secs)
        }
        let sub = (oauth["subscriptionType"] as? String)?.lowercased()
        let plan: String?
        switch sub {
        case "max": plan = "Max"
        case "pro": plan = "Pro"
        case "team": plan = "Team"
        case "enterprise": plan = "Enterprise"
        case let s? where !s.isEmpty: plan = s.capitalized
        default: plan = nil
        }
        return Credentials(accessToken: token, expiresAt: expiresAt, plan: plan)
    }
}

/// Lit les quotas Claude (5 h / 7 j) pour un ou plusieurs cookies locaux (`claude-accounts.json`).
actor ClaudeCookieReader {
    private struct OrgCache {
        let uuid: String
        let plan: String?
        let cookieHash: Int
    }
    private var caches: [String: OrgCache] = [:]

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 15
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    func invalidateCache(accountId: String? = nil) {
        if let accountId { caches.removeValue(forKey: accountId) }
        else { caches.removeAll() }
    }

    func fetchLimits() async -> ProviderLimits? {
        guard let first = ClaudeCookieStore.loadAccounts().first else { return nil }
        return try? await fetchAccount(id: first.id, label: first.label, cookie: first.cookie)
    }

    func fetchAllAccounts() async -> [AccountLimitsSnapshot] {
        let accounts = ClaudeCookieStore.loadAccounts()
        var out: [AccountLimitsSnapshot] = []
        for acc in accounts {
            if let l = try? await fetchAccount(id: acc.id, label: acc.label, cookie: acc.cookie) {
                out.append(AccountLimitsSnapshot(id: acc.id, label: acc.label, limits: l, isLocalAuto: false))
            }
        }
        return out
    }

    func fetchLimitsThrowing() async throws -> ProviderLimits {
        guard let first = ClaudeCookieStore.loadAccounts().first else { throw ClaudeCookieError.missingCookie }
        return try await fetchAccount(id: first.id, label: first.label, cookie: first.cookie)
    }

    func fetchAccount(id: String, label: String, cookie rawCookie: String) async throws -> ProviderLimits {
        let cookie = ClaudeCookieStore.normalize(rawCookie)
        guard !cookie.isEmpty else { throw ClaudeCookieError.missingCookie }
        let h = cookie.hashValue
        if let c = caches[id], c.cookieHash != h { caches.removeValue(forKey: id) }

        let (orgUUID, plan) = try await resolveOrg(id: id, cookie: cookie, hash: h)
        guard let url = URL(string: "https://claude.ai/api/organizations/\(orgUUID)/usage") else {
            throw ClaudeCookieError.invalidResponse
        }
        let data = try await get(url: url, cookie: cookie, cacheKey: id)
        guard let limits = parseClaudeUsageJSON(data, plan: plan, source: "cookie", accountLabel: label) else {
            throw ClaudeCookieError.invalidResponse
        }
        return limits
    }

    private func resolveOrg(id: String, cookie: String, hash: Int) async throws -> (String, String?) {
        if let c = caches[id], c.cookieHash == hash { return (c.uuid, c.plan) }
        guard let url = URL(string: "https://claude.ai/api/organizations") else {
            throw ClaudeCookieError.invalidResponse
        }
        let data = try await get(url: url, cookie: cookie, cacheKey: id)
        guard let orgs = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], !orgs.isEmpty else {
            throw ClaudeCookieError.noOrganization
        }
        let chosen = orgs.first { ($0["capabilities"] as? [String])?.contains("chat") == true } ?? orgs[0]
        guard let uuid = chosen["uuid"] as? String, !uuid.isEmpty else {
            throw ClaudeCookieError.noOrganization
        }
        let caps = (chosen["capabilities"] as? [String]) ?? []
        let plan: String? = caps.contains("claude_max") ? "Max" : (caps.contains("claude_pro") ? "Pro" : nil)
        caches[id] = OrgCache(uuid: uuid, plan: plan, cookieHash: hash)
        return (uuid, plan)
    }

    private func get(url: URL, cookie: String, cacheKey: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        req.setValue("https://claude.ai/settings/usage", forHTTPHeaderField: "Referer")

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw ClaudeCookieError.network(error.localizedDescription)
        }
        if let http = resp as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 {
                invalidateCache(accountId: cacheKey)
                throw ClaudeCookieError.unauthorized
            }
            if !(200..<300).contains(http.statusCode) {
                throw ClaudeCookieError.network("HTTP \(http.statusCode)")
            }
        }
        return data
    }
}

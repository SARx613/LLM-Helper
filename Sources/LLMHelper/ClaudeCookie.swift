import Foundation

/// Stockage local (0600) du cookie de session claude.ai pour lire les quotas 5h / 7j sans extension navigateur.
enum ClaudeCookieStore {
    static var fileURL: URL { AppPaths.support.appendingPathComponent("claude-cookie.txt") }

    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        if s.lowercased().hasPrefix("cookie:") {
            s = String(s.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        // Supporte le format copié depuis Firefox DevTools : sessionKey:"sk-ant-sid02-..."
        if s.lowercased().hasPrefix("sessionkey:") {
            s = String(s.dropFirst(11)).trimmingCharacters(in: .whitespaces)
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !s.isEmpty else { return "" }
        // Si l'utilisateur a collé uniquement la valeur brute du cookie sessionKey (ex. sk-ant-sid01-...)
        if !s.contains("=") {
            return "sessionKey=\(s)"
        }
        return s
    }

    static func load() -> String? {
        guard let data = try? Data(contentsOf: fileURL),
              let s = String(data: data, encoding: .utf8) else { return nil }
        let norm = normalize(s)
        return norm.isEmpty ? nil : norm
    }

    static var isConfigured: Bool { load() != nil }

    static func save(_ raw: String) {
        let norm = normalize(raw)
        if norm.isEmpty {
            clear()
            return
        }
        try? Data(norm.utf8).write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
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
func parseClaudeUsageJSON(_ data: Data, plan: String?, source: String) -> ProviderLimits? {
    guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var windows: [LimitWindow] = []
    func add(_ key: String, _ label: String) {
        guard let obj = j[key] as? [String: Any],
              let util = (obj["utilization"] as? NSNumber)?.doubleValue else { return }
        let reset = (obj["resets_at"] as? String).flatMap { parseISODate($0) }
        windows.append(LimitWindow(label: label, usedPercent: util, resetsAt: reset))
    }
    add("five_hour", "Session 5 h")
    add("seven_day", "Semaine")
    add("seven_day_opus", "Opus · semaine")
    add("seven_day_sonnet", "Sonnet · semaine")
    add("seven_day_cowork", "Cowork · semaine")
    add("seven_day_oauth_apps", "Apps · semaine")

    guard !windows.isEmpty else { return nil }
    return ProviderLimits(windows: windows, plan: plan, updated: Date(), source: source)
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
        // Ne pas envoyer un jeton déjà expiré (évite les 401/429 tant que Claude Code ne l'a pas renouvelé).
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
            // Claude Code a peut-être renouvelé le jeton dans le trousseau : on relit une fois.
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
        guard let limits = parseClaudeUsageJSON(data, plan: creds.plan, source: "oauth") else { return .failed }
        return .ok(limits)
    }

    private func loadCredentials(forceReload: Bool) -> Credentials? {
        if !forceReload, let c = cached {
            if let exp = c.expiresAt, exp.timeIntervalSinceNow > 60 {
                return c
            }
            if c.expiresAt == nil {
                return c
            }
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
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        do {
            try proc.run()
        } catch {
            return nil
        }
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

/// Lit directement les quotas Claude (5 h / 7 j) via https://claude.ai/api/organizations/<uuid>/usage
/// avec le cookie de session local — indépendant de tout navigateur ou extension.
actor ClaudeCookieReader {
    private var cachedOrgUUID: String?
    private var cachedPlan: String?
    private var lastCookieHash: Int?

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 15
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    func invalidateCache() {
        cachedOrgUUID = nil
        cachedPlan = nil
        lastCookieHash = nil
    }

    func fetchLimits() async -> ProviderLimits? {
        try? await fetchLimitsThrowing()
    }

    func fetchLimitsThrowing() async throws -> ProviderLimits {
        guard let cookie = ClaudeCookieStore.load() else { throw ClaudeCookieError.missingCookie }
        let h = cookie.hashValue
        if lastCookieHash != h {
            cachedOrgUUID = nil
            cachedPlan = nil
            lastCookieHash = h
        }

        let (orgUUID, plan) = try await resolveOrg(cookie: cookie)
        guard let url = URL(string: "https://claude.ai/api/organizations/\(orgUUID)/usage") else {
            throw ClaudeCookieError.invalidResponse
        }
        let data = try await get(url: url, cookie: cookie)
        guard let limits = parseClaudeUsageJSON(data, plan: plan, source: "cookie") else {
            throw ClaudeCookieError.invalidResponse
        }
        return limits
    }

    private func resolveOrg(cookie: String) async throws -> (String, String?) {
        if let u = cachedOrgUUID { return (u, cachedPlan) }
        guard let url = URL(string: "https://claude.ai/api/organizations") else {
            throw ClaudeCookieError.invalidResponse
        }
        let data = try await get(url: url, cookie: cookie)
        guard let orgs = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], !orgs.isEmpty else {
            throw ClaudeCookieError.noOrganization
        }
        let chosen = orgs.first { ($0["capabilities"] as? [String])?.contains("chat") == true } ?? orgs[0]
        guard let uuid = chosen["uuid"] as? String, !uuid.isEmpty else {
            throw ClaudeCookieError.noOrganization
        }
        let caps = (chosen["capabilities"] as? [String]) ?? []
        let plan: String? = caps.contains("claude_max") ? "Max" : (caps.contains("claude_pro") ? "Pro" : nil)
        cachedOrgUUID = uuid
        cachedPlan = plan
        return (uuid, plan)
    }

    private func get(url: URL, cookie: String) async throws -> Data {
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
                invalidateCache()
                throw ClaudeCookieError.unauthorized
            }
            if !(200..<300).contains(http.statusCode) {
                throw ClaudeCookieError.network("HTTP \(http.statusCode)")
            }
        }
        return data
    }
}

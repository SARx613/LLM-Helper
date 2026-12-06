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
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ClaudeCookieError.invalidResponse
        }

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

        guard !windows.isEmpty else { throw ClaudeCookieError.invalidResponse }
        return ProviderLimits(windows: windows, plan: plan, updated: Date(), source: "cookie")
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

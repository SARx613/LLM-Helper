import Foundation

enum AccountAuthKind: String, Codable, CaseIterable, Identifiable {
    case cookie
    case apiKey

    var id: String { rawValue }
    var title: String { self == .cookie ? "Cookie session" : "Clé API" }
}

/// Compte externe enregistré localement (permissions 0600) pour n'importe quel provider.
struct SavedAccount: Codable, Identifiable {
    var id: String
    var provider: Provider
    var label: String
    var authKind: AccountAuthKind
    var secret: String
}

/// Gestionnaire multi-comptes universel (Claude, OpenAI/Codex, Gemini, Mistral, OpenRouter).
enum AccountsStore {
    static var url: URL { AppPaths.accountsFile }

    static func load() -> [SavedAccount] {
        if let data = try? Data(contentsOf: url),
           let arr = try? JSONDecoder().decode([SavedAccount].self, from: data) {
            return arr.filter { !$0.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        // Migration transparente depuis l'ancien claude-accounts.json
        let legacy = ClaudeCookieStore.loadAccounts()
        if !legacy.isEmpty {
            let migrated = legacy.map {
                SavedAccount(id: $0.id, provider: .claude, label: $0.label, authKind: .cookie, secret: $0.cookie)
            }
            save(migrated)
            return migrated
        }
        return []
    }

    static func save(_ accounts: [SavedAccount]) {
        if let data = try? JSONEncoder().encode(accounts) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    @discardableResult
    static func upsert(id: String? = nil, provider: Provider, label: String, authKind: AccountAuthKind, rawSecret: String) -> SavedAccount? {
        let cleaned: String
        if provider == .claude && authKind == .cookie {
            cleaned = ClaudeCookieStore.normalize(rawSecret)
        } else if authKind == .cookie {
            cleaned = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
        } else {
            cleaned = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleaned.isEmpty else { return nil }

        var all = load()
        let countForProv = all.filter { $0.provider == provider }.count
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = trimmedLabel.isEmpty ? "\(provider.shortName) \(countForProv + 1)" : trimmedLabel

        if let id, let idx = all.firstIndex(where: { $0.id == id }) {
            all[idx].label = finalLabel
            all[idx].secret = cleaned
            all[idx].authKind = authKind
            save(all)
            if provider == .claude && authKind == .cookie {
                ClaudeCookieStore.upsertAccount(id: id, label: finalLabel, rawCookie: cleaned)
            }
            return all[idx]
        }

        let newAcc = SavedAccount(
            id: "\(provider.rawValue):\(UUID().uuidString.prefix(8))",
            provider: provider,
            label: finalLabel,
            authKind: authKind,
            secret: cleaned
        )
        all.append(newAcc)
        save(all)
        if provider == .claude && authKind == .cookie {
            ClaudeCookieStore.upsertAccount(id: newAcc.id, label: finalLabel, rawCookie: cleaned)
        }
        return newAcc
    }

    static func remove(id: String) {
        var all = load()
        let removed = all.first { $0.id == id }
        all.removeAll { $0.id == id }
        save(all)
        if removed?.provider == .claude {
            ClaudeCookieStore.removeAccount(id: id)
        }
    }

    static func accounts(for provider: Provider) -> [SavedAccount] {
        load().filter { $0.provider == provider }
    }
}

enum AccountReaderError: LocalizedError {
    case unsupported
    case invalidCredentials
    case network(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: return "Ce type d'authentification ne permet pas de lire des quotas en direct."
        case .invalidCredentials: return "Identifiant invalide ou expiré (HTTP 401/403)."
        case .network(let m): return "Erreur réseau : \(m)"
        }
    }
}

/// Lecteur multi-providers pour comptes OpenAI (cookie ChatGPT), OpenRouter, Mistral et Gemini (clé API).
actor UniversalAccountReader {
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 15
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    func fetch(_ acc: SavedAccount, claudeReader: ClaudeCookieReader) async throws -> ProviderLimits {
        switch (acc.provider, acc.authKind) {
        case (.claude, .cookie):
            return try await claudeReader.fetchAccount(id: acc.id, label: acc.label, cookie: acc.secret)
        case (.claude, .apiKey):
            return try await validateAnthropicKey(acc)
        case (.openai, .cookie):
            return try await fetchChatGPTCookie(acc)
        case (.openai, .apiKey):
            return try await validateOpenAIKey(acc)
        case (.openrouter, .apiKey):
            return try await fetchOpenRouter(acc)
        case (.mistral, .apiKey):
            return try await validateMistralKey(acc)
        case (.gemini, .apiKey):
            return try await validateGeminiKey(acc)
        default:
            throw AccountReaderError.unsupported
        }
    }

    func fetchAllNonClaude(claudeReader: ClaudeCookieReader) async -> [AccountLimitsSnapshot] {
        let accounts = AccountsStore.load().filter { $0.provider != .claude }
        var out: [AccountLimitsSnapshot] = []
        for acc in accounts {
            if let l = try? await fetch(acc, claudeReader: claudeReader) {
                out.append(AccountLimitsSnapshot(id: acc.id, label: acc.label, limits: l, isLocalAuto: false, provider: acc.provider))
            }
        }
        return out
    }

    // MARK: - OpenAI / ChatGPT Cookie (Codex Web usage)

    private func fetchChatGPTCookie(_ acc: SavedAccount) async throws -> ProviderLimits {
        let cookieHeader: String
        let raw = acc.secret
        var directToken: String?
        if raw.hasPrefix("eyJ") && !raw.contains("=") {
            directToken = raw
            cookieHeader = ""
        } else if raw.contains("=") {
            cookieHeader = raw
        } else {
            cookieHeader = "__Secure-next-auth.session-token=\(raw)"
        }

        let accessToken: String
        if let directToken {
            accessToken = directToken
        } else {
            guard let sURL = URL(string: "https://chatgpt.com/api/auth/session") else { throw AccountReaderError.network("URL") }
            var sr = URLRequest(url: sURL)
            sr.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            sr.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            sr.setValue("application/json", forHTTPHeaderField: "Accept")
            let (sData, sResp) = try await session.data(for: sr)
            if let h = sResp as? HTTPURLResponse, h.statusCode == 401 || h.statusCode == 403 {
                throw AccountReaderError.invalidCredentials
            }
            guard let sj = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any],
                  let tok = sj["accessToken"] as? String, !tok.isEmpty else {
                throw AccountReaderError.invalidCredentials
            }
            accessToken = tok
        }

        guard let uURL = URL(string: "https://chatgpt.com/backend-api/wham/usage") else { throw AccountReaderError.network("URL") }
        var ur = URLRequest(url: uURL)
        ur.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        ur.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        ur.setValue("application/json", forHTTPHeaderField: "Accept")
        if !cookieHeader.isEmpty { ur.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        let (data, resp) = try await session.data(for: ur)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw h.statusCode == 401 || h.statusCode == 403
                ? AccountReaderError.invalidCredentials
                : AccountReaderError.network("HTTP \(h.statusCode)")
        }
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AccountReaderError.network("JSON invalide")
        }
        let rl = (j["rate_limit"] as? [String: Any]) ?? [:]
        var windows: [LimitWindow] = []
        for key in ["primary_window", "secondary_window"] {
            guard let w = rl[key] as? [String: Any],
                  let used = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
            let secs = (w["limit_window_seconds"] as? NSNumber)?.intValue ?? 0
            let reset: Date?
            if let at = (w["reset_at"] as? NSNumber)?.doubleValue { reset = Date(timeIntervalSince1970: at) }
            else if let after = (w["reset_after_seconds"] as? NSNumber)?.doubleValue { reset = Date().addingTimeInterval(after) }
            else { reset = nil }
            let label = windowLabel(minutes: secs / 60, fallback: key == "primary_window" ? "Session 5 h" : "Semaine")
            windows.append(LimitWindow(label: label, usedPercent: used, resetsAt: reset))
        }
        var credits: QuotaCreditInfo?
        if let cr = j["credits"] as? [String: Any], let bal = (cr["balance"] as? NSNumber)?.doubleValue, bal > 0 {
            credits = QuotaCreditInfo(label: "Crédits Codex", detail: String(format: "$%.2f", bal), isAvailable: true)
        }
        guard !windows.isEmpty else { throw AccountReaderError.network("Pas de fenêtre de quota") }
        let plan = (j["plan_type"] as? String)?.capitalized
        return ProviderLimits(windows: windows, plan: plan, updated: Date(), source: "cookie", accountLabel: acc.label, credits: credits)
    }

    // MARK: - OpenRouter (Solde + limites + crédits exacts)

    private func fetchOpenRouter(_ acc: SavedAccount) async throws -> ProviderLimits {
        guard let kURL = URL(string: "https://openrouter.ai/api/v1/auth/key") else { throw AccountReaderError.network("URL") }
        var req = URLRequest(url: kURL)
        req.setValue("Bearer \(acc.secret)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw h.statusCode == 401 || h.statusCode == 403 ? AccountReaderError.invalidCredentials : AccountReaderError.network("HTTP \(h.statusCode)")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let d = root["data"] as? [String: Any] else {
            throw AccountReaderError.network("Réponse invalide")
        }
        let usage = (d["usage"] as? NSNumber)?.doubleValue ?? 0
        let limit = (d["limit"] as? NSNumber)?.doubleValue
        let isFree = (d["is_free_tier"] as? Bool) ?? false

        var windows: [LimitWindow] = []
        if let limit, limit > 0 {
            windows.append(LimitWindow(label: "Budget clé", usedPercent: min(usage / limit * 100, 100), resetsAt: nil))
        }
        // Essaie aussi /credits pour le solde total du compte
        var creditsDetail = String(format: "$%.2f utilisés", usage)
        if let cURL = URL(string: "https://openrouter.ai/api/v1/credits") {
            var cr = URLRequest(url: cURL)
            cr.setValue("Bearer \(acc.secret)", forHTTPHeaderField: "Authorization")
            if let (cd, cp) = try? await session.data(for: cr), (cp as? HTTPURLResponse)?.statusCode == 200,
               let co = (try? JSONSerialization.jsonObject(with: cd)) as? [String: Any],
               let cdata = co["data"] as? [String: Any],
               let total = (cdata["total_credits"] as? NSNumber)?.doubleValue,
               let totalUsed = (cdata["total_usage"] as? NSNumber)?.doubleValue {
                let rem = max(total - totalUsed, 0)
                creditsDetail = String(format: "Solde $%.2f / $%.2f", rem, total)
                if windows.isEmpty && total > 0 {
                    windows.append(LimitWindow(label: "Crédits", usedPercent: min(totalUsed / total * 100, 100), resetsAt: nil))
                }
            }
        }
        if windows.isEmpty {
            windows.append(LimitWindow(label: isFree ? "Free tier" : "Pay-as-you-go", usedPercent: 0, resetsAt: nil))
        }
        return ProviderLimits(
            windows: windows,
            plan: isFree ? "Free" : "API",
            updated: Date(),
            source: "api",
            accountLabel: acc.label,
            credits: QuotaCreditInfo(label: "OpenRouter", detail: creditsDetail, isAvailable: true)
        )
    }

    // MARK: - Validation clés API (Anthropic, OpenAI, Mistral, Gemini)

    private func validateAnthropicKey(_ acc: SavedAccount) async throws -> ProviderLimits {
        guard let url = URL(string: "https://api.anthropic.com/v1/models") else { throw AccountReaderError.network("URL") }
        var req = URLRequest(url: url)
        req.setValue(acc.secret, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let (_, resp) = try await session.data(for: req)
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            throw AccountReaderError.invalidCredentials
        }
        return ProviderLimits(
            windows: [LimitWindow(label: "API active", usedPercent: 0, resetsAt: nil)],
            plan: "API", updated: Date(), source: "api", accountLabel: acc.label,
            credits: QuotaCreditInfo(label: "Clé Anthropic", detail: "Connectée (facturation à l'usage)", isAvailable: true)
        )
    }

    private func validateOpenAIKey(_ acc: SavedAccount) async throws -> ProviderLimits {
        guard let url = URL(string: "https://api.openai.com/v1/models") else { throw AccountReaderError.network("URL") }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(acc.secret)", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await session.data(for: req)
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            throw AccountReaderError.invalidCredentials
        }
        return ProviderLimits(
            windows: [LimitWindow(label: "API active", usedPercent: 0, resetsAt: nil)],
            plan: "API", updated: Date(), source: "api", accountLabel: acc.label,
            credits: QuotaCreditInfo(label: "Clé OpenAI", detail: "Connectée (facturation à l'usage)", isAvailable: true)
        )
    }

    private func validateMistralKey(_ acc: SavedAccount) async throws -> ProviderLimits {
        guard let url = URL(string: "https://api.mistral.ai/v1/models") else { throw AccountReaderError.network("URL") }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(acc.secret)", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await session.data(for: req)
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            throw AccountReaderError.invalidCredentials
        }
        return ProviderLimits(
            windows: [LimitWindow(label: "API active", usedPercent: 0, resetsAt: nil)],
            plan: "API", updated: Date(), source: "api", accountLabel: acc.label,
            credits: QuotaCreditInfo(label: "Clé Mistral", detail: "Connectée", isAvailable: true)
        )
    }

    private func validateGeminiKey(_ acc: SavedAccount) async throws -> ProviderLimits {
        guard let q = acc.secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?key=\(q)") else {
            throw AccountReaderError.network("URL")
        }
        let (_, resp) = try await session.data(for: URLRequest(url: url))
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            throw AccountReaderError.invalidCredentials
        }
        return ProviderLimits(
            windows: [LimitWindow(label: "AI Studio API", usedPercent: 0, resetsAt: nil)],
            plan: "API", updated: Date(), source: "api", accountLabel: acc.label,
            credits: QuotaCreditInfo(label: "Clé Gemini", detail: "Connectée (AI Studio)", isAvailable: true)
        )
    }
}

import Foundation

struct ProviderHealth: Codable {
    enum State: String, Codable { case operational, degraded, outage }
    var state: State
    var summary: String
    var updated: Date
    var url: String
}

/// Surveille l'état officiel des API (Anthropic, OpenAI, Google Cloud Gemini, Mistral) toutes les 10 min.
actor ProviderStatusMonitor {
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        return URLSession(configuration: cfg)
    }()

    func checkAll() async -> [Provider: ProviderHealth] {
        var out: [Provider: ProviderHealth] = [:]
        await withTaskGroup(of: (Provider, ProviderHealth)?.self) { group in
            group.addTask { await self.checkStatuspage(.claude, api: "https://status.anthropic.com/api/v2/summary.json", web: "https://status.anthropic.com") }
            group.addTask { await self.checkStatuspage(.openai, api: "https://status.openai.com/api/v2/summary.json", web: "https://status.openai.com") }
            group.addTask { await self.checkStatuspage(.mistral, api: "https://status.mistral.ai/api/v2/summary.json", web: "https://status.mistral.ai") }
            group.addTask { await self.checkGoogleCloud() }
            for await res in group {
                if let (p, h) = res { out[p] = h }
            }
        }
        return out
    }

    private func checkStatuspage(_ p: Provider, api: String, web: String) async -> (Provider, ProviderHealth)? {
        guard let url = URL(string: api),
              let (data, resp) = try? await session.data(for: URLRequest(url: url)),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let st = j["status"] as? [String: Any],
              let indicator = (st["indicator"] as? String)?.lowercased() else { return nil }
        let desc = (st["description"] as? String) ?? ""
        let state: ProviderHealth.State
        switch indicator {
        case "none": state = .operational
        case "minor", "maintenance": state = .degraded
        default: state = .outage
        }
        return (p, ProviderHealth(state: state, summary: desc, updated: Date(), url: web))
    }

    private func checkGoogleCloud() async -> (Provider, ProviderHealth)? {
        guard let url = URL(string: "https://status.cloud.google.com/incidents.json"),
              let (data, resp) = try? await session.data(for: URLRequest(url: url)),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        let active = arr.first { inc in
            guard inc["end"] == nil else { return false }
            let txt = ((inc["external_desc"] as? String) ?? "").lowercased()
            let svc = ((inc["service_name"] as? String) ?? "").lowercased()
            return txt.contains("gemini") || svc.contains("vertex") || svc.contains("gemini") || svc.contains("ai platform")
        }
        if let active {
            let desc = (active["external_desc"] as? String) ?? "Incident Gemini / Vertex AI"
            return (.gemini, ProviderHealth(state: .degraded, summary: desc, updated: Date(), url: "https://status.cloud.google.com"))
        }
        return (.gemini, ProviderHealth(state: .operational, summary: "Opérationnel", updated: Date(), url: "https://status.cloud.google.com"))
    }
}

// MARK: - Fil d'actualités IA, startups, Claude Code builders, modèles & prix

enum NewsCategory: String, CaseIterable, Codable, Identifiable {
    case all = "Tout"
    case builders = "Builders & Code"
    case models = "Modèles & Prix"
    case startups = "Startups & Idées"
    case announcements = "Annonces"

    var id: String { rawValue }
}

struct ModelNewsItem: Codable, Identifiable {
    var id: String
    var kind: String            // "new_model", "price_drop", "builder", "startup", "announcement"
    var provider: String
    var title: String
    var detail: String
    var sourceName: String? = nil
    var points: Int? = nil
    var date: Date
    var url: String?

    var category: NewsCategory {
        switch kind {
        case "new_model", "price_drop": return .models
        case "builder": return .builders
        case "startup": return .startups
        default: return .announcements
        }
    }
}

@MainActor
final class ModelNewsStore: ObservableObject {
    static let shared = ModelNewsStore()

    @Published private(set) var items: [ModelNewsItem] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefresh: Date?

    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    init() {
        load()
    }

    func recordCatalogDiff(added: [(model: String, input: Double, output: Double)],
                           priceDrops: [(model: String, oldIn: Double, newIn: Double, oldOut: Double, newOut: Double)]) {
        let now = Date()
        var addedItems: [ModelNewsItem] = []
        for m in added.prefix(8) {
            let prov = Self.guessProvider(m.model)
            let id = "new:\(m.model)"
            guard !items.contains(where: { $0.id == id }) else { continue }
            addedItems.append(ModelNewsItem(
                id: id, kind: "new_model", provider: prov,
                title: "Nouveau modèle : \(m.model)",
                detail: String(format: "$%.2f / $%.2f par M tokens", m.input * 1e6, m.output * 1e6),
                sourceName: "LiteLLM", date: now, url: Self.docsURL(for: prov)
            ))
        }
        for p in priceDrops.prefix(6) {
            let prov = Self.guessProvider(p.model)
            let pct = p.oldIn > 0 ? Int(((p.oldIn - p.newIn) / p.oldIn * 100).rounded()) : 0
            let id = "drop:\(p.model):\(Int(p.newIn * 1e8))"
            guard !items.contains(where: { $0.id == id }) else { continue }
            addedItems.append(ModelNewsItem(
                id: id, kind: "price_drop", provider: prov,
                title: "Baisse de prix (\(pct > 0 ? "-\(pct) %" : "MAJ")) : \(p.model)",
                detail: String(format: "$%.2f → $%.2f / $%.2f → $%.2f (par M)", p.oldIn * 1e6, p.newIn * 1e6, p.oldOut * 1e6, p.newOut * 1e6),
                sourceName: "LiteLLM", date: now, url: Self.docsURL(for: prov)
            ))
        }
        if !addedItems.isEmpty {
            merge(addedItems)
            if AppSettings.shared.alertOnNewModel, let first = addedItems.first {
                QuotaNotifier.shared.sendInfo(title: first.title, body: first.detail)
            }
        }
    }

    /// Récupère un vrai feed IA complet : builders Claude Code, startups IA, lancements & annonces officielles.
    /// Zéro spam de status page / pannes résolues.
    func refreshFeeds() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        var fetched: [ModelNewsItem] = []
        await withTaskGroup(of: [ModelNewsItem].self) { group in
            group.addTask { await Self.fetchHN(query: "claude code", kind: "builder", minPoints: 40, limit: 12) }
            group.addTask { await Self.fetchHN(query: "built with AI startup revenue OR sold OR launched", kind: "startup", minPoints: 30, limit: 10) }
            group.addTask { await Self.fetchHN(query: "LLM benchmark OR Gemini OR Codex", kind: "builder", minPoints: 45, limit: 10) }
            group.addTask { await Self.fetchRSS(url: "https://techcrunch.com/category/artificial-intelligence/feed/", source: "TechCrunch AI", kind: "startup", provider: "openai", limit: 12) }
            group.addTask { await Self.fetchRSS(url: "https://openai.com/news/rss.xml", source: "ChatGPT / OpenAI", kind: "announcement", provider: "openai", limit: 8) }
            group.addTask { await Self.fetchRSS(url: "https://blog.google/technology/ai/rss/", source: "Google AI", kind: "announcement", provider: "gemini", limit: 8) }
            for await batch in group {
                fetched.append(contentsOf: batch)
            }
        }

        if !fetched.isEmpty {
            merge(fetched)
        }
        lastRefresh = Date()
    }

    private func merge(_ incoming: [ModelNewsItem]) {
        var byID: [String: ModelNewsItem] = [:]
        // Purge les anciens items RSS status.openai.com (incidents résolus)
        for it in items where !it.id.hasPrefix("rss:https://status.") && it.sourceName != "status.openai.com" {
            byID[it.id] = it
        }
        for it in incoming {
            byID[it.id] = it
        }
        items = Array(byID.values.sorted { $0.date > $1.date }.prefix(80))
        save()
    }

    private static func fetchHN(query: String, kind: String, minPoints: Int, limit: Int) async -> [ModelNewsItem] {
        guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://hn.algolia.com/api/v1/search_by_date?query=\(q)&tags=story&numericFilters=points>\(minPoints)&hitsPerPage=\(limit)") else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("LLM-Helper/2.1", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let hits = root["hits"] as? [[String: Any]] else { return [] }

        let iso = ISO8601DateFormatter()
        return hits.compactMap { h -> ModelNewsItem? in
            guard let oid = h["objectID"] as? String,
                  let title = h["title"] as? String, !title.isEmpty else { return nil }
            let pts = (h["points"] as? NSNumber)?.intValue ?? 0
            let comments = (h["num_comments"] as? NSNumber)?.intValue ?? 0
            let storyURL = (h["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? "https://news.ycombinator.com/item?id=\(oid)"
            let created = (h["created_at"] as? String).flatMap { iso.date(from: $0) } ?? Date()
            let domain = URL(string: storyURL)?.host?.replacingOccurrences(of: "www.", with: "") ?? "Hacker News"
            return ModelNewsItem(
                id: "hn:\(oid)",
                kind: kind,
                provider: guessProvider(title),
                title: title,
                detail: "\(pts) pts · \(comments) comm. · \(domain)",
                sourceName: "Hacker News",
                points: pts,
                date: created,
                url: storyURL
            )
        }
    }

    private static func fetchRSS(url urlStr: String, source: String, kind: String, provider: String, limit: Int) async -> [ModelNewsItem] {
        guard let url = URL(string: urlStr) else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("LLM-Helper/2.1", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        let xml = String(decoding: data, as: UTF8.self)
        let chunks = xml.components(separatedBy: "<item>").dropFirst().prefix(limit)
        let rfc = DateFormatter()
        rfc.locale = Locale(identifier: "en_US_POSIX")
        rfc.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"

        return chunks.compactMap { chunk -> ModelNewsItem? in
            guard let rawTitle = tag("title", in: chunk),
                  let rawLink = tag("link", in: chunk) else { return nil }
            let title = cleanHTML(rawTitle)
            let link = cleanHTML(rawLink)
            guard !title.isEmpty, !link.isEmpty else { return nil }
            let rawDesc = tag("description", in: chunk).map(cleanHTML) ?? source
            let desc = rawDesc.count > 130 ? String(rawDesc.prefix(127)) + "…" : rawDesc
            let date = tag("pubDate", in: chunk).flatMap { rfc.date(from: cleanHTML($0)) } ?? Date()
            return ModelNewsItem(
                id: "feed:\(link)",
                kind: kind,
                provider: guessProvider(title, fallback: provider),
                title: title,
                detail: desc.isEmpty ? source : desc,
                sourceName: source,
                date: date,
                url: link
            )
        }
    }

    private static func cleanHTML(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "<![CDATA[", with: "")
            .replacingOccurrences(of: "]]>", with: "")
        t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&amp;", "&"), ("&quot;", "\""), ("&#039;", "'"), ("&#8217;", "’"),
            ("&#8216;", "‘"), ("&#8220;", "“"), ("&#8221;", "”"), ("&#8211;", "–"),
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"),
        ]
        for (a, b) in entities { t = t.replacingOccurrences(of: a, with: b) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let r1 = text.range(of: "<\(name)>"),
              let r2 = text.range(of: "</\(name)>", range: r1.upperBound..<text.endIndex) else { return nil }
        return String(text[r1.upperBound..<r2.lowerBound])
    }

    private static func guessProvider(_ text: String, fallback: String = "claude") -> String {
        let m = text.lowercased()
        if m.contains("claude") || m.contains("anthropic") { return "claude" }
        if m.contains("gemini") || m.contains("google") || m.contains("deepmind") { return "gemini" }
        if m.contains("mistral") || m.contains("codestral") || m.contains("magistral") { return "mistral" }
        if m.contains("gpt") || m.contains("openai") || m.contains("chatgpt") || m.contains("codex") { return "openai" }
        return fallback
    }

    private static func docsURL(for provider: String) -> String {
        switch provider {
        case "claude": return "https://platform.claude.com/docs/en/release-notes/overview"
        case "gemini": return "https://ai.google.dev/gemini-api/docs/release-notes"
        case "mistral": return "https://docs.mistral.ai/resources/release-notes/"
        default: return "https://platform.openai.com/docs/changelog"
        }
    }

    private func load() {
        if let data = try? Data(contentsOf: AppPaths.newsFile),
           let arr = try? decoder.decode([ModelNewsItem].self, from: data) {
            // Supprime immédiatement les anciens items de pannes résolues
            items = arr.filter { !$0.id.hasPrefix("rss:https://status.") && $0.sourceName != "status.openai.com" }
        }
    }

    private func save() {
        if let data = try? encoder.encode(items) {
            try? data.write(to: AppPaths.newsFile, options: .atomic)
        }
    }
}

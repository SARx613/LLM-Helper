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

// MARK: - Nouveautés modèles & baisses de tarifs (détection automatique via LiteLLM + flux RSS)

struct ModelNewsItem: Codable, Identifiable {
    var id: String
    var kind: String            // "new_model", "price_drop", "release"
    var provider: String
    var title: String
    var detail: String
    var date: Date
    var url: String?
}

@MainActor
final class ModelNewsStore: ObservableObject {
    static let shared = ModelNewsStore()

    @Published private(set) var items: [ModelNewsItem] = []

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
                id: id,
                kind: "new_model",
                provider: prov,
                title: "Nouveau modèle : \(m.model)",
                detail: String(format: "$%.2f / $%.2f par M tokens", m.input * 1e6, m.output * 1e6),
                date: now,
                url: Self.docsURL(for: prov)
            ))
        }
        for p in priceDrops.prefix(6) {
            let prov = Self.guessProvider(p.model)
            let pct = p.oldIn > 0 ? Int(((p.oldIn - p.newIn) / p.oldIn * 100).rounded()) : 0
            let id = "drop:\(p.model):\(Int(p.newIn * 1e8))"
            guard !items.contains(where: { $0.id == id }) else { continue }
            addedItems.append(ModelNewsItem(
                id: id,
                kind: "price_drop",
                provider: prov,
                title: "Baisse de prix (\(pct > 0 ? "-\(pct) %" : "MAJ")) : \(p.model)",
                detail: String(format: "$%.2f → $%.2f / $%.2f → $%.2f (par M)", p.oldIn * 1e6, p.newIn * 1e6, p.oldOut * 1e6, p.newOut * 1e6),
                date: now,
                url: Self.docsURL(for: prov)
            ))
        }
        if !addedItems.isEmpty {
            items = Array((addedItems + items).prefix(30))
            save()
            if AppSettings.shared.alertOnNewModel, let first = addedItems.first {
                QuotaNotifier.shared.sendInfo(title: first.title, body: first.detail)
            }
        }
    }

    /// Récupère aussi les derniers billets/incidents officiels (OpenAI RSS changelog).
    func refreshFeeds() async {
        guard let url = URL(string: "https://status.openai.com/history.rss") else { return }
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
        let xml = String(decoding: data, as: UTF8.self)
        var parsed: [ModelNewsItem] = []
        let chunks = xml.components(separatedBy: "<item>").dropFirst().prefix(3)
        for chunk in chunks {
            guard let title = Self.tag("title", in: chunk),
                  let link = Self.tag("link", in: chunk) else { continue }
            let clean = title.replacingOccurrences(of: "<![CDATA[", with: "").replacingOccurrences(of: "]]>", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let id = "rss:\(link)"
            if !items.contains(where: { $0.id == id }) {
                parsed.append(ModelNewsItem(id: id, kind: "release", provider: "openai", title: clean, detail: "status.openai.com", date: Date(), url: link))
            }
        }
        if !parsed.isEmpty {
            items = Array((parsed + items).prefix(30))
            save()
        }
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let r1 = text.range(of: "<\(name)>"),
              let r2 = text.range(of: "</\(name)>", range: r1.upperBound..<text.endIndex) else { return nil }
        return String(text[r1.upperBound..<r2.lowerBound])
    }

    private static func guessProvider(_ model: String) -> String {
        let m = model.lowercased()
        if m.contains("claude") { return "claude" }
        if m.contains("gemini") { return "gemini" }
        if m.contains("mistral") || m.contains("codestral") || m.contains("magistral") { return "mistral" }
        return "openai"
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
            items = arr
        }
    }

    private func save() {
        if let data = try? encoder.encode(items) {
            try? data.write(to: AppPaths.newsFile, options: .atomic)
        }
    }
}

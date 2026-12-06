import Foundation

struct Rates {
    var input: Double       // USD par token
    var output: Double
    var cacheRead: Double
    var cacheWrite: Double
    var cacheWrite1h: Double
}

/// Table de prix : LiteLLM (cache local, rafraîchie en ligne) + compléments livrés avec l'app + repli intégré.
/// L'app est autonome : aucune dépendance à une autre application installée.
final class PricingBook: @unchecked Sendable {
    static let shared = PricingBook()

    private let lock = NSLock()
    private var table: [String: Rates] = [:]
    private var aliases: [(NSRegularExpression, String)] = []
    private var memo: [String: Rates] = [:]

    static var supplementURL: URL { AppPaths.support.appendingPathComponent("pricing-supplement.json") }

    init() {
        Self.installSeeds()
        loadLocal()
    }

    /// Copie dans le dossier de l'app les tarifs livrés dans le bundle : les compléments (prix et alias de modèles)
    /// sont toujours remplacés par la version livrée ; la table LiteLLM n'est copiée que si elle est absente
    /// (premier lancement hors ligne), sinon la version rafraîchie en ligne est conservée.
    static func installSeeds() {
        guard let res = Bundle.main.resourceURL else { return }
        let fm = FileManager.default
        let supp = res.appendingPathComponent("pricing-supplement.json")
        if fm.fileExists(atPath: supp.path) {
            try? fm.removeItem(at: supplementURL)
            try? fm.copyItem(at: supp, to: supplementURL)
        }
        let seed = res.appendingPathComponent("litellm-seed.json")
        if fm.fileExists(atPath: seed.path), !fm.fileExists(atPath: AppPaths.litellm.path) {
            try? fm.copyItem(at: seed, to: AppPaths.litellm)
        }
    }

    /// « LiteLLM du 4 déc. + compléments intégrés » pour l'affichage.
    static var sourceNote: String {
        let date = (try? FileManager.default.attributesOfItem(atPath: AppPaths.litellm.path))?[.modificationDate] as? Date
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.dateFormat = "d MMM"
        return "Tarifs : LiteLLM" + (date.map { " du " + f.string(from: $0) } ?? "") + " + compléments intégrés"
    }

    // MARK: - Chargement

    private func loadLocal() {
        var newTable: [String: Rates] = [:]
        var newAliases: [(NSRegularExpression, String)] = []
        if let data = try? Data(contentsOf: AppPaths.litellm) { parseLiteLLM(data, into: &newTable) }
        if let data = try? Data(contentsOf: Self.supplementURL) { parseSupplement(data, table: &newTable, aliases: &newAliases) }
        lock.lock()
        table = newTable
        aliases = newAliases
        memo.removeAll()
        lock.unlock()
    }

    func reloadFromDisk() {
        loadLocal()
    }

    private static func prefixPriority(_ key: String) -> Int {
        guard let slash = key.firstIndex(of: "/") else { return 0 }
        let prefix = key[..<slash]
        if prefix == "anthropic" || prefix == "openai" || prefix == "gemini" || prefix == "mistral" { return 1 }
        if prefix == "vertex_ai" || prefix == "bedrock" { return 2 }
        return 3
    }

    private func parseLiteLLM(_ data: Data, into local: inout [String: Rates]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var barePriority: [String: Int] = [:]
        for (key, value) in root {
            guard let d = value as? [String: Any],
                  let input = (d["input_cost_per_token"] as? NSNumber)?.doubleValue else { continue }
            let output = (d["output_cost_per_token"] as? NSNumber)?.doubleValue ?? 0
            let lk = key.lowercased()
            let claude = lk.contains("claude")
            let cacheRead = (d["cache_read_input_token_cost"] as? NSNumber)?.doubleValue ?? input * (claude ? 0.1 : 0.25)
            let cacheWrite = (d["cache_creation_input_token_cost"] as? NSNumber)?.doubleValue ?? input * (claude ? 1.25 : 1.0)
            let r = Rates(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
                          cacheWrite1h: claude ? input * 2 : cacheWrite)
            let prio = Self.prefixPriority(lk)
            if prio == 0 {
                local[lk] = r
                barePriority[lk] = 0
            } else {
                local[lk] = r
                if let slash = lk.lastIndex(of: "/") {
                    let bare = String(lk[lk.index(after: slash)...])
                    if prio < (barePriority[bare] ?? 99) {
                        local[bare] = r
                        barePriority[bare] = prio
                    }
                }
            }
        }
    }

    private func parseSupplement(_ data: Data, table: inout [String: Rates], aliases: inout [(NSRegularExpression, String)]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let pricing = root["pricing"] as? [String: Any] {
            for (name, v) in pricing {
                guard let d = v as? [String: Any],
                      let i = (d["input_per_million"] as? NSNumber)?.doubleValue,
                      let o = (d["output_per_million"] as? NSNumber)?.doubleValue else { continue }
                let cr = (d["cache_read_per_million"] as? NSNumber)?.doubleValue ?? i * 0.1
                let cw = (d["cache_write_per_million"] as? NSNumber)?.doubleValue ?? i
                table[name.lowercased()] = Rates(input: i / 1e6, output: o / 1e6, cacheRead: cr / 1e6,
                                                 cacheWrite: cw / 1e6, cacheWrite1h: cw / 1e6)
            }
        }
        if let rules = root["alias_rules"] as? [[String: Any]] {
            for r in rules {
                if let p = r["pattern"] as? String, let c = r["canonical"] as? String,
                   let re = try? NSRegularExpression(pattern: p) {
                    aliases.append((re, c))
                }
            }
        }
    }

    func refreshRemote() async {
        guard let url = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              data.count > 10_000 else { return }
        try? data.write(to: AppPaths.litellm, options: .atomic)
        reloadFromDisk()
    }

    // MARK: - Résolution

    func rates(model: String, provider: Provider) -> Rates {
        let memoKey = provider.rawValue + "|" + model
        lock.lock(); defer { lock.unlock() }
        if let r = memo[memoKey] { return r }
        let r = resolve(model: model, provider: provider)
        memo[memoKey] = r
        return r
    }

    func cost(of e: UsageEvent) -> Double {
        if let inferred = e.inferredCost { return inferred }
        let r = rates(model: e.model, provider: e.provider)
        return Double(e.input) * r.input
            + Double(e.output) * r.output
            + Double(e.cacheRead) * r.cacheRead
            + Double(e.cacheWrite) * r.cacheWrite
            + Double(e.cacheWrite1h) * r.cacheWrite1h
    }

    private func resolve(model: String, provider: Provider) -> Rates {
        var m = model.lowercased()
        if let slash = m.lastIndex(of: "/") { m = String(m[m.index(after: slash)...]) }
        m = m.replacingOccurrences(of: "[1m]", with: "")

        for (re, canon) in aliases {
            let range = NSRange(model.startIndex..., in: model)
            if re.firstMatch(in: model, range: range) != nil, let r = table[canon.lowercased()] { return r }
        }

        var variants = [m]
        for suf in ["-xhigh", "-high", "-medium", "-low", "-h", "-m", "-l"] where m.hasSuffix(suf) {
            variants.append(String(m.dropLast(suf.count)))
        }
        if let re = try? NSRegularExpression(pattern: "-\\d{8}$") {
            let stripped = re.stringByReplacingMatches(in: m, range: NSRange(m.startIndex..., in: m), withTemplate: "")
            variants.append(stripped)
        }
        variants.append(m.replacingOccurrences(of: "-latest", with: ""))
        variants.append(m.replacingOccurrences(of: ".", with: "-"))
        if let re = try? NSRegularExpression(pattern: "(\\d)-(\\d)") {
            variants.append(re.stringByReplacingMatches(in: m, range: NSRange(m.startIndex..., in: m), withTemplate: "$1.$2"))
        }
        for v in variants { if let r = table[v] { return r } }

        var best: (String, Rates)?
        for (k, r) in table where k.count >= 8 && m.hasPrefix(k) {
            if best == nil || k.count > best!.0.count { best = (k, r) }
        }
        if let b = best { return b.1 }

        return Self.fallback(model: m, provider: provider)
    }

    /// Prix de repli (USD / million de tokens) quand le modèle est inconnu.
    private static func fallback(model m: String, provider: Provider) -> Rates {
        func mk(_ i: Double, _ o: Double, claude: Bool = false) -> Rates {
            Rates(input: i / 1e6, output: o / 1e6,
                  cacheRead: i * (claude ? 0.1 : 0.25) / 1e6,
                  cacheWrite: i * (claude ? 1.25 : 1.0) / 1e6,
                  cacheWrite1h: i * (claude ? 2.0 : 1.0) / 1e6)
        }
        if m.contains("opus") { return mk(5, 25, claude: true) }
        if m.contains("sonnet") { return mk(3, 15, claude: true) }
        if m.contains("haiku") { return mk(1, 5, claude: true) }
        if m.contains("fable") { return mk(3, 15, claude: true) }
        if m.contains("claude") { return mk(3, 15, claude: true) }
        if m.contains("flash-lite") { return mk(0.1, 0.4) }
        if m.contains("flash") { return mk(0.3, 2.5) }
        if m.contains("gemini") { return mk(1.25, 10) }
        if m.contains("mini") || m.contains("nano") { return mk(0.25, 2) }
        if m.contains("gpt") || m.hasPrefix("o3") || m.hasPrefix("o4") { return mk(1.25, 10) }
        if m.contains("codestral") { return mk(0.3, 0.9) }
        if m.contains("small") { return mk(0.2, 0.6) }
        if m.contains("mistral") || m.contains("magistral") { return mk(2, 6) }
        switch provider {
        case .claude: return mk(3, 15, claude: true)
        case .openai: return mk(1.25, 10)
        case .gemini: return mk(1.25, 10)
        case .mistral: return mk(2, 6)
        }
    }
}

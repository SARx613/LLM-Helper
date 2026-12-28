import Foundation

/// Calibration de l'estimation des chats web et déduction des usages distants (Claude Code Web,
/// mobile, autre appareil…) à partir des limites d'abonnement (fenêtre 5 h) pour Claude, Gemini et OpenAI.
///
/// Principe :
/// 1. Entre deux lectures de la limite, le pourcentage consommé augmente de Δ%. Le coût local exact
///    (CLI / IDE) et le coût web estimé (~3,5 car./token) sur la même période sont connus.
/// 2. On estime d'abord `percentPerDollar` (% de quota par $ API) dès qu'on a assez de mesures locales,
///    avec un a priori par abonnement (Pro / Max / Plus) avant convergence.
/// 3. Dès qu'on a aussi des chats web, on ajuste Δ% ≈ a·LOCAL + b·WEB par moindres carrés ; le facteur
///    de correction du web vaut b/a.
/// 4. Si Δ% dépasse ce qu'expliquent les évènements locaux + web, l'excédent est attribué à un usage
///    distant (`Source.remote`) et converti en coût équivalent via `Δ%_inexpliqué / percentPerDollar`.

struct CalibrationPoint: Codable {
    var ts: Date
    var dPct: Double
    var cli: Double
    var web: Double
}

struct CalibrationBucket: Codable {
    var startPct: Double
    var startTs: Date
    var lastPct: Double
    var lastTs: Date
    var resetsAt: Date
    var cli = 0.0
    var web = 0.0
}

struct QuotaCheckpoint: Codable {
    var ts: Date
    var percent: Double
    var resetsAt: Date
    var attributedRemotePct: Double = 0
}

struct CalibrationFit {
    var factor: Double          // multiplicateur à appliquer au coût web estimé
    var percentPerDollar: Double
    var points: Int
}

struct RateEstimate {
    var percentPerDollar: Double
    var learned: Bool           // true si appris sur les mesures locales, false si a priori par plan
    var points: Int
}

struct InferredRemoteDelta {
    var deltaPct: Double
    var cost: Double
    var ts: Date
    var key: String
}

struct Calibration: Codable {
    var points: [CalibrationPoint] = []
    var open: CalibrationBucket?
    var lastQuota: QuotaCheckpoint?

    /// Un point = une tranche de 20 min. Découper par durée évite le biais d'arrondi du pourcentage.
    static let bucketSpan: TimeInterval = 20 * 60
    static let minTotalPercent = 10.0
    static let maxGap: TimeInterval = 15 * 60
    static let minPoints = 12
    static let minDollars = 0.5
    static let factorRange = 0.25...6.0
    static let rateRange = 0.15...25.0

    /// A priori (% de la fenêtre 5 h par $ API) avant d'avoir assez de mesures locales.
    static func priorPercentPerDollar(provider: Provider, plan: String?) -> Double {
        let p = (plan ?? "").lowercased()
        switch provider {
        case .claude:
            if p.contains("max") { return 0.7 }
            return 3.3   // Claude Pro ≈ $30 / fenêtre 5 h
        case .gemini:
            if p.contains("ultra") { return 1.0 }
            return 3.0   // Gemini / Antigravity Pro
        case .openai:
            if p.contains("pro") { return 0.8 }
            return 3.0   // ChatGPT Plus
        case .mistral, .openrouter:
            return 3.0
        }
    }

    /// Estime `% / $` à partir de l'ajustement complet (CLI + web), ou des points locaux seuls,
    /// ou en dernier recours d'un a priori selon l'abonnement.
    func rateEstimate(provider: Provider, plan: String?) -> RateEstimate {
        if let f = fit() {
            return RateEstimate(percentPerDollar: f.percentPerDollar, learned: true, points: f.points)
        }
        // Points purement locaux (sans web) : suffit pour calibrer %/$ très vite.
        let localOnly = points.filter { $0.cli >= 0.05 && $0.web < 0.01 && $0.dPct >= 0 }
        let sumCli = localOnly.reduce(0.0) { $0 + $1.cli }
        let sumPct = localOnly.reduce(0.0) { $0 + $1.dPct }
        if localOnly.count >= 2, sumCli >= 1.0, sumPct >= 4.0 {
            let r = min(max(sumPct / sumCli, Self.rateRange.lowerBound), Self.rateRange.upperBound)
            return RateEstimate(percentPerDollar: r, learned: true, points: localOnly.count)
        }
        return RateEstimate(percentPerDollar: Self.priorPercentPerDollar(provider: provider, plan: plan),
                            learned: false, points: localOnly.count)
    }

    /// Observe une lecture de quota : met à jour la calibration ET détecte un éventuel saut de quota
    /// inexpliqué par les évènements locaux + web (ex. Claude Code en ligne, mobile, autre machine).
    mutating func observe(
        ts: Date,
        percent: Double,
        resetsAt: Date?,
        windowDuration: TimeInterval = 5 * 3600,
        provider: Provider = .claude,
        plan: String? = nil,
        costs: (Date, Date) -> (cli: Double, web: Double)
    ) -> InferredRemoteDelta? {
        guard let resetsAt else { open = nil; return nil }
        let pct = min(max(percent, 0), 100)

        // 1) Mise à jour de la tranche de calibration (20 min)
        if var b = open, abs(b.resetsAt.timeIntervalSince(resetsAt)) < 300, pct >= b.lastPct,
           ts.timeIntervalSince(b.lastTs) <= Self.maxGap {
            if ts > b.lastTs {
                let c = costs(b.lastTs, ts)
                b.cli += c.cli
                b.web += c.web
                b.lastTs = ts
                b.lastPct = pct
                if ts.timeIntervalSince(b.startTs) >= Self.bucketSpan {
                    let dPct = pct - b.startPct
                    // On n'enregistre un point de calibration que s'il y a eu une activité locale/web
                    // significative (évite de polluer la pente avec des tranches purement distantes).
                    let rate = rateEstimate(provider: provider, plan: plan).percentPerDollar
                    let expectedMax = max((b.cli + b.web) * rate * 3.5, 2.0)
                    if b.cli + b.web >= 0.05, dPct <= expectedMax {
                        points.append(CalibrationPoint(ts: ts, dPct: dPct, cli: b.cli, web: b.web))
                        prune(now: ts)
                    }
                    open = CalibrationBucket(startPct: pct, startTs: ts, lastPct: pct, lastTs: ts, resetsAt: resetsAt)
                } else {
                    open = b
                }
            }
        } else {
            open = CalibrationBucket(startPct: pct, startTs: ts, lastPct: pct, lastTs: ts, resetsAt: resetsAt)
        }

        // 2) Détection d'usage distant / non capté via le delta de pourcentage
        let rate = rateEstimate(provider: provider, plan: plan).percentPerDollar
        let wf = fit()?.factor ?? 1.0
        var inferred: InferredRemoteDelta?

        if let prev = lastQuota, abs(prev.resetsAt.timeIntervalSince(resetsAt)) < 300, pct >= prev.percent {
            if ts > prev.ts, pct > prev.percent {
                let dPct = pct - prev.percent
                let c = costs(prev.ts, ts)
                let expectedPct = (c.cli + c.web * wf) * rate
                let unexplained = dPct - expectedPct
                let threshold = (c.cli + c.web) < 0.05 ? 1.5 : 3.0
                if unexplained >= threshold {
                    let cost = unexplained / rate
                    let key = "r:\(provider.rawValue):\(Int(resetsAt.timeIntervalSince1970)):\(Int(pct.rounded()))"
                    inferred = InferredRemoteDelta(deltaPct: unexplained, cost: cost, ts: ts, key: key)
                    lastQuota = QuotaCheckpoint(ts: ts, percent: pct, resetsAt: resetsAt,
                                                attributedRemotePct: prev.attributedRemotePct + unexplained)
                } else {
                    lastQuota = QuotaCheckpoint(ts: ts, percent: pct, resetsAt: resetsAt,
                                                attributedRemotePct: prev.attributedRemotePct)
                }
            }
            // Si pct == prev.percent, on garde prev.ts pour ne pas couper une activité en cours
            // avant la prochaine montée du pourcentage.
        } else {
            // Nouvelle fenêtre (ou premier relevé d'une fenêtre déjà entamée, ex. session Claude Code
            // en ligne faite plus tôt ce matin avant l'ouverture de l'app).
            var attr = 0.0
            if pct >= 3.0 {
                let windowStart = resetsAt.addingTimeInterval(-windowDuration)
                let c = costs(windowStart, ts)
                let expectedPct = (c.cli + c.web * wf) * rate
                let unexplained = pct - expectedPct
                if unexplained >= 3.0 {
                    let cost = unexplained / rate
                    let key = "r:\(provider.rawValue):\(Int(resetsAt.timeIntervalSince1970)):init:\(Int(pct.rounded()))"
                    inferred = InferredRemoteDelta(deltaPct: unexplained, cost: cost, ts: ts, key: key)
                    attr = unexplained
                }
            }
            lastQuota = QuotaCheckpoint(ts: ts, percent: pct, resetsAt: resetsAt, attributedRemotePct: attr)
        }

        return inferred
    }

    private mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-30 * 86400)
        points.removeAll { $0.ts < cutoff }
        if points.count > 300 { points.removeFirst(points.count - 300) }
    }

    func fit() -> CalibrationFit? {
        guard points.count >= Self.minPoints else { return nil }
        var saa = 0.0, sab = 0.0, sbb = 0.0, sya = 0.0, syb = 0.0, cli = 0.0, web = 0.0
        for p in points {
            saa += p.cli * p.cli; sab += p.cli * p.web; sbb += p.web * p.web
            sya += p.dPct * p.cli; syb += p.dPct * p.web
            cli += p.cli; web += p.web
        }
        guard cli >= Self.minDollars, web >= Self.minDollars,
              points.reduce(0, { $0 + $1.dPct }) >= Self.minTotalPercent else { return nil }
        let det = saa * sbb - sab * sab
        // CLI et web trop proportionnels : impossible de les séparer.
        guard det > 0.02 * saa * sbb else { return nil }
        let a = (sya * sbb - syb * sab) / det
        let b = (syb * saa - sya * sab) / det
        guard a > 0, b > 0 else { return nil }
        let f = min(max(b / a, Self.factorRange.lowerBound), Self.factorRange.upperBound)
        return CalibrationFit(factor: f, percentPerDollar: a, points: points.count)
    }

    /// Données collectées vs. données nécessaires, pour l'affichage.
    var progress: (points: Int, needed: Int, cli: Double, web: Double) {
        (points.count, Self.minPoints, points.reduce(0) { $0 + $1.cli }, points.reduce(0) { $0 + $1.web })
    }
}

/// Conteneur multi-providers (rétrocompatible avec l'ancien `calibration.json` Claude-only).
struct CalibrationStore: Codable {
    var providers: [String: Calibration] = [:]

    subscript(_ p: Provider) -> Calibration {
        get { providers[p.rawValue] ?? Calibration() }
        set { providers[p.rawValue] = newValue }
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let map = try? c.decode([String: Calibration].self, forKey: .providers) {
            self.providers = map
        } else if let legacy = try? Calibration(from: decoder) {
            self.providers = [Provider.claude.rawValue: legacy]
        }
    }

    private enum CodingKeys: String, CodingKey { case providers }
}

enum CalibrationSelfTest {
    /// Simule 10 fenêtres de 5 h avec k = 2 %/$ et un vrai facteur web de 1,6 (pourcentages entiers,
    /// comme l'API), plus un saut distant de +20 % sans activité locale ; vérifie les deux.
    static func run() -> Bool {
        var rng = SystemRandomNumberGenerator()
        let trueK = 2.0, trueFactor = 1.6
        var cal = Calibration()
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        var firstFitAt: Int?
        for window in 0..<10 {
            let resets = t.addingTimeInterval(5 * 3600)
            var cum = 0.0
            _ = cal.observe(ts: t, percent: 0, resetsAt: resets) { _, _ in (0, 0) }
            for _ in 0..<240 {   // 4 h d'activité, une lecture par minute
                t = t.addingTimeInterval(60)
                let kind = Int.random(in: 0..<3, using: &rng)
                let cli = kind != 1 ? Double.random(in: 0...0.12, using: &rng) : 0
                let web = kind != 0 ? Double.random(in: 0...0.10, using: &rng) : 0
                cum += trueK * (cli + trueFactor * web)
                _ = cal.observe(ts: t, percent: min(cum.rounded(), 100), resetsAt: resets) { _, _ in (cli, web) }
                if firstFitAt == nil, cal.fit() != nil { firstFitAt = window }
            }
            t = resets.addingTimeInterval(60)
        }
        guard let f = cal.fit() else { print("selftest: pas d'ajustement (\(cal.points.count) points)"); return false }
        let fitOK = abs(f.factor - trueFactor) < 0.4 && abs(f.percentPerDollar - trueK) < 0.5

        // Test détection distante : +20% sans activité locale → doit estimer ~$10 (±$2.5)
        let r2 = t.addingTimeInterval(5 * 3600)
        _ = cal.observe(ts: t, percent: 10, resetsAt: r2) { _, _ in (5.0, 0) }
        t = t.addingTimeInterval(180)
        let remote = cal.observe(ts: t, percent: 30, resetsAt: r2) { _, _ in (0, 0) }
        let remoteOK = remote != nil && abs((remote?.cost ?? 0) - 10.0) < 2.5
        print("selftest: facteur \(String(format: "%.2f", f.factor)) (vrai \(trueFactor)), %/$ \(String(format: "%.2f", f.percentPerDollar)) (vrai \(trueK)), \(f.points) points, 1er ajustement fenêtre \(firstFitAt.map(String.init) ?? "-"), remote=\(remote.map { String(format: "$%.2f", $0.cost) } ?? "nil") → \(fitOK && remoteOK ? "OK" : "ÉCHEC")")
        return fitOK && remoteOK
    }
}

import Foundation
import SwiftUI

struct AccountRecommendation {
    let provider: Provider
    let label: String
    let windowLabel: String
    let freePercent: Double
    let hoursToReset: Double?
    let urgencyScore: Double     // % libre par heure restante (plus élevé = expire plus vite)
    let resetNote: String?
    let reason: String
}

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshot = Snapshot.empty
    @Published private(set) var limits: [Provider: ProviderLimits] = [:]
    @Published private(set) var accountLimits: [Provider: [AccountLimitsSnapshot]] = [:]
    @Published private(set) var health: [Provider: ProviderHealth] = [:]
    @Published private(set) var extensionLastSeen: Date?
    @Published private(set) var extensionVersion: String?
    @Published var savedAccounts: [SavedAccount] = AccountsStore.load()
    @Published var hasClaudeCookie: Bool = !AccountsStore.accounts(for: .claude).isEmpty
    @Published private(set) var isScanning = true

    static let bundledExtensionVersion: String = {
        let url = AppPaths.extensionDir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let v = j["version"] as? String else { return "1.5.0" }
        return v
    }()

    var extensionNeedsReload: Bool {
        guard extensionLastSeen != nil else { return false }
        guard let v = extensionVersion else { return true }
        return AppUpdater.isNewer(Self.bundledExtensionVersion, than: v)
    }

    @Published var isRefreshing = false
    @Published private(set) var lastUpdate = Date()
    @Published private(set) var calibration = CalibrationStore()
    @Published private(set) var webFits: [Provider: CalibrationFit] = [:]
    @Published private(set) var rateEstimates: [Provider: RateEstimate] = [:]

    private var events: [String: UsageEvent] = [:]
    private var webContext: [String: Int] = [:]
    private var recomputeTask: Task<Void, Never>?

    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    init() {
        loadWebEvents()
        loadRemoteEvents()
        loadLimits()
        loadAccountsLimits()
        loadCalibration()
        scheduleRecompute()
    }

    // MARK: - Ingestion

    func ingest(_ evs: [UsageEvent]) {
        for e in evs { events[e.key] = e }
        scheduleRecompute()
    }

    func finishFirstScan() {
        isScanning = false
        for (p, l) in limits { calibrateAndInfer(p, l) }
        scheduleRecompute()
    }

    func setHealth(_ map: [Provider: ProviderHealth]) {
        health = map
        QuotaNotifier.shared.observeHealth(map)
    }

    func setLimits(_ provider: Provider, _ new: ProviderLimits) {
        if let old = limits[provider], old.updated > new.updated { return }
        limits[provider] = new
        saveLimits()
        lastUpdate = Date()
        QuotaNotifier.shared.observe(provider: provider, limits: new, accountLabel: new.accountLabel)
        if !isScanning {
            calibrateAndInfer(provider, new)
        }
    }

    func upsertAccountLimits(_ provider: Provider, _ snap: AccountLimitsSnapshot) {
        var tagged = snap
        tagged.provider = provider
        var list = accountLimits[provider] ?? []
        if let idx = list.firstIndex(where: { $0.id == tagged.id }) {
            if list[idx].limits.updated <= tagged.limits.updated { list[idx] = tagged }
        } else {
            list.append(tagged)
        }
        accountLimits[provider] = list
        saveAccountsLimits()
        QuotaNotifier.shared.observe(provider: provider, limits: tagged.limits, accountLabel: tagged.label)
        if let first = list.first, first.id == tagged.id {
            setLimits(provider, tagged.limits)
        } else if limits[provider] == nil {
            setLimits(provider, tagged.limits)
        }
    }

    func removeAccountLimits(provider: Provider, id: String) {
        var list = accountLimits[provider] ?? []
        list.removeAll { $0.id == id }
        accountLimits[provider] = list
        saveAccountsLimits()
        if let first = list.first {
            limits[provider] = first.limits
            saveLimits()
        }
    }

    func reloadAccounts() {
        savedAccounts = AccountsStore.load()
        hasClaudeCookie = savedAccounts.contains { $0.provider == .claude && $0.authKind == .cookie }
    }

    /// Liste unifiée de tous les comptes connus (auto + ajoutés manuellement) pour les réglages barre de menus.
    func allAccountSnapshots() -> [AccountLimitsSnapshot] {
        var out: [AccountLimitsSnapshot] = []
        for p in Provider.allCases {
            if let list = accountLimits[p], !list.isEmpty {
                out.append(contentsOf: list.map { var s = $0; s.provider = p; return s })
            } else if let l = limits[p], !l.windows.isEmpty {
                out.append(AccountLimitsSnapshot(
                    id: "\(p.rawValue):default",
                    label: l.accountLabel ?? p.shortName,
                    limits: l,
                    isLocalAuto: true,
                    provider: p
                ))
            }
        }
        return out
    }

    /// Routeur intelligent : équilibre le % dépensable ET le temps restant avant reset (« use it or lose it »).
    /// Ex. 92 % semaine libre qui reset dans 7 h (13,1 %/h) passe largement devant 73 % qui reset dans 3,5 j (0,9 %/h).
    /// Exclut les forfaits gratuits (ex. ChatGPT Free sans Codex) et les fenêtres vides « Mois : 0 % ».
    func recommendedAccount(now: Date = Date()) -> AccountRecommendation? {
        let candidates = allAccountSnapshots().compactMap { snap -> AccountRecommendation? in
            guard let p = snap.provider else { return nil }
            if health[p]?.state == .outage { return nil }
            let planLower = (snap.limits.plan ?? "").lowercased()
            if planLower.contains("free") { return nil }
            let relevantWindows: [LimitWindow] = {
                if p == .gemini, snap.limits.windows.contains(where: { $0.group == "Gemini" }) {
                    return snap.limits.windows.filter { $0.group == "Gemini" }
                }
                return snap.limits.windows
            }()
            // Ignore les fenêtres purement indicatives « Mois: 0% » sans véritable abonnement
            let real = relevantWindows.filter { w in
                let isEmptyMonthly = w.label.lowercased() == "mois" && w.usedPercent <= 0.1 && snap.limits.source == "web"
                return !isEmptyMonthly && (w.windowDuration != nil || w.usedPercent > 0)
            }
            guard !real.isEmpty else { return nil }

            let isSession: (LimitWindow) -> Bool = { $0.label.lowercased().contains("5 h") || ($0.windowDuration ?? 0) <= 6 * 3600 }
            let isLong: (LimitWindow) -> Bool = {
                let l = $0.label.lowercased()
                return l.contains("semaine") || l.contains("week") || l.contains("mois") || ($0.windowDuration ?? 0) > 24 * 3600
            }

            // Si la session courte (5 h) est saturée (>= 92 %), ce compte n'est pas utilisable immédiatement.
            let sessionWin = real.first(where: isSession)
            let sessionFree = sessionWin.map { max(0, 100 - $0.effectivePercent(now: now)) } ?? 100
            guard sessionFree >= 8 else { return nil }

            // Priorité à la fenêtre longue (semaine/mois) qui a un reset futur : perdre une semaine de quota pèse bien plus que 5 h.
            let longWithReset = real.filter { isLong($0) && ($0.resetsAt.map { $0 > now } ?? false) }
            let chosen: LimitWindow
            let chosenIsLong: Bool
            if let lw = longWithReset.max(by: { a, b in
                let aFree = max(0, 100 - a.effectivePercent(now: now))
                let bFree = max(0, 100 - b.effectivePercent(now: now))
                let aH = max((a.resetsAt!.timeIntervalSince(now)) / 3600, 0.5)
                let bH = max((b.resetsAt!.timeIntervalSince(now)) / 3600, 0.5)
                return (aFree / aH) < (bFree / bH)
            }) {
                chosen = lw
                chosenIsLong = true
            } else if let lw = real.first(where: isLong) {
                chosen = lw
                chosenIsLong = true
            } else {
                chosen = sessionWin ?? real[0]
                chosenIsLong = false
            }

            let free = max(0, 100 - chosen.effectivePercent(now: now))
            guard free >= 10 else { return nil }

            let hoursLeft: Double? = chosen.resetsAt.flatMap { r in
                r > now ? max(r.timeIntervalSince(now) / 3600, 0.5) : nil
            }
            // Score d'urgence : % libre / heures restantes, pondéré pour :
            // - privilégier les fenêtres longues (semaine/mois) vs 5 h (×1.8)
            // - freiner si la session 5 h est déjà bien entamée (< 30 % dispo)
            let rawRate = hoursLeft.map { free / $0 } ?? (free / 168.0)
            let durationWeight = chosenIsLong ? 1.8 : 0.45
            let throttleFactor = sessionFree < 30 ? max(0.35, sessionFree / 30.0) : 1.0
            let expiryBonus = (chosenIsLong && (hoursLeft ?? 999) <= 24) ? 1.4 : 1.0
            let score = rawRate * durationWeight * throttleFactor * expiryBonus

            let resetNote = chosen.resetsAt.flatMap { $0 > now ? "reset \(Fmt.countdown(to: $0, now: now))" : nil }
            let shortWinLabel: String = {
                let l = chosen.label.lowercased()
                if l.contains("semaine") || l.contains("week") { return "sem." }
                if l.contains("mois") { return "mois" }
                if l.contains("5 h") { return "5 h" }
                return chosen.label
            }()
            let displayLabel: String = {
                if snap.label.lowercased() == "openai" { return "ChatGPT" }
                if p == .gemini && snap.label.contains("@") { return "Gemini" }
                return snap.label
            }()
            let rateText = hoursLeft.map { h in
                String(format: "≈ %.1f %%/h à dépenser avant expiration (reset %@)", free / h, Fmt.countdown(to: now.addingTimeInterval(h * 3600), now: now)).replacingOccurrences(of: ".", with: ",")
            } ?? "Quota le plus disponible"
            let sessionNote = (chosenIsLong && sessionWin != nil && sessionFree < 99)
                ? " · Session 5 h : \(Int(sessionFree.rounded())) % libre"
                : ""
            let reason = "\(chosen.label) : \(Int(free.rounded())) % libre — \(rateText)\(sessionNote)"

            return AccountRecommendation(
                provider: p,
                label: displayLabel,
                windowLabel: shortWinLabel,
                freePercent: free,
                hoursToReset: hoursLeft,
                urgencyScore: score,
                resetNote: resetNote,
                reason: reason
            )
        }
        guard candidates.count >= 2 else { return nil }
        return candidates.max { a, b in
            if abs(a.urgencyScore - b.urgencyScore) > 0.05 { return a.urgencyScore < b.urgencyScore }
            return a.freePercent < b.freePercent
        }
    }

    /// Un service n'apparaît que s'il a de l'usage sur 30 jours, une limite entamée, ou un compte enregistré.
    func isConnected(_ p: Provider) -> Bool {
        if (snapshot.summaries[.month]?.providers[p]?.totals.all ?? 0) > 0 { return true }
        if (snapshot.summaries[.month]?.providers[p]?.cost ?? 0) > 0 { return true }
        if let accounts = accountLimits[p], !accounts.isEmpty { return true }
        if savedAccounts.contains(where: { $0.provider == p }) { return true }
        return limits[p]?.windows.contains { $0.effectivePercent() > 0 } ?? false
    }

    // MARK: - Exports CSV / JSON

    func exportCSV() -> String {
        let iso = ISO8601DateFormatter()
        var lines = ["date,provider,source,model,project,input_tokens,output_tokens,cache_read,cache_write,cost_usd"]
        let pricing = PricingBook.shared
        for e in events.values.sorted(by: { $0.ts < $1.ts }) where SnapshotBuilder.isValidEvent(e) {
            let cost = pricing.cost(of: e)
            let proj = (e.project ?? "").replacingOccurrences(of: ",", with: " ")
            let mod = e.model.replacingOccurrences(of: ",", with: " ")
            lines.append(String(format: "%@,%@,%@,%@,%@,%d,%d,%d,%d,%.6f",
                                iso.string(from: e.ts), e.provider.rawValue, e.source.rawValue,
                                mod, proj, e.input, e.output, e.cacheRead, e.cacheWrite + e.cacheWrite1h, cost))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func exportJSON() -> String { statusJSON() }

    /// Réponse JSON read-only pour `GET http://127.0.0.1:47821/status`.
    func statusJSON() -> String {
        let iso = ISO8601DateFormatter()
        var obj: [String: Any] = [
            "app": "llm-helper",
            "updated": iso.string(from: lastUpdate),
        ]
        if let rec = recommendedAccount() {
            var recObj: [String: Any] = [
                "provider": rec.provider.rawValue,
                "label": rec.label,
                "windowLabel": rec.windowLabel,
                "freePercent": (rec.freePercent * 10).rounded() / 10,
                "urgencyScore": (rec.urgencyScore * 100).rounded() / 100,
                "reason": rec.reason,
            ]
            if let h = rec.hoursToReset { recObj["hoursToReset"] = (h * 10).rounded() / 10 }
            obj["recommended"] = recObj
        }
        var costs: [String: Any] = [:]
        for p in Period.allCases {
            let s = snapshot.summaries[p] ?? Summary()
            var byProv: [String: Any] = [:]
            for prov in Provider.allCases {
                guard let ps = s.providers[prov] else { continue }
                byProv[prov.rawValue] = [
                    "cost": (ps.cost * 100).rounded() / 100,
                    "tokens": ps.totals.all,
                    "cacheSavings": (ps.cacheSavings * 100).rounded() / 100,
                ]
            }
            costs[p.rawValue] = [
                "total": (s.total * 100).rounded() / 100,
                "tokens": s.totalTokens,
                "cacheSavings": (s.totalCacheSavings * 100).rounded() / 100,
                "providers": byProv,
                "projects": s.projects.prefix(10).map { ["name": $0.name, "cost": ($0.cost * 100).rounded() / 100, "tokens": $0.tokens] },
            ]
        }
        obj["costs"] = costs
        var limObj: [String: Any] = [:]
        for (p, l) in limits {
            limObj[p.rawValue] = [
                "plan": l.plan ?? "",
                "source": l.source,
                "updated": iso.string(from: l.updated),
                "windows": l.windows.map { w -> [String: Any] in
                    var wd: [String: Any] = ["label": w.label, "usedPercent": (w.effectivePercent() * 10).rounded() / 10]
                    if let r = w.resetsAt { wd["resetsAt"] = iso.string(from: r) }
                    return wd
                },
            ]
        }
        obj["limits"] = limObj
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    // MARK: - Calibration & détection d'usage distant

    private func trackedWindow(for provider: Provider, in l: ProviderLimits) -> (window: LimitWindow, duration: TimeInterval)? {
        switch provider {
        case .claude:
            if let w = l.windows.first(where: { $0.label.hasPrefix("Session 5") }) { return (w, 5 * 3600) }
            return nil
        case .gemini:
            if let w = l.windows.first(where: { $0.group == "Gemini" && $0.label.contains("5 h") }) { return (w, 5 * 3600) }
            if let w = l.windows.first(where: { $0.group == "Gemini" && $0.label.lowercased().contains("semaine") }) { return (w, 7 * 86400) }
            return nil
        case .openai:
            if let w = l.windows.first(where: { $0.label.hasPrefix("Session") }) { return (w, 5 * 3600) }
            return nil
        case .mistral, .openrouter:
            return nil
        }
    }

    private func calibrateAndInfer(_ provider: Provider, _ l: ProviderLimits) {
        if provider == .gemini, l.source == "antigravity" { return }
        guard let target = trackedWindow(for: provider, in: l) else { return }
        let pricing = PricingBook.shared
        let evs = events
        var cal = calibration[provider]

        let inferred = cal.observe(
            ts: l.updated,
            percent: target.window.usedPercent,
            resetsAt: target.window.resetsAt,
            windowDuration: target.duration,
            provider: provider,
            plan: l.plan
        ) { from, to in
            var exact = 0.0, web = 0.0
            for e in evs.values where e.provider == provider && e.ts > from && e.ts <= to && SnapshotBuilder.isValidEvent(e) {
                switch e.source {
                case .cli: exact += pricing.cost(of: e)
                case .ide: if provider != .claude { exact += pricing.cost(of: e) }
                case .web: web += pricing.cost(of: e)
                case .remote: if e.inferredCost == nil { exact += pricing.cost(of: e) }
                }
            }
            return (exact, web)
        }

        calibration[provider] = cal
        let fit = cal.fit()
        let rate = cal.rateEstimate(provider: provider, plan: l.plan)
        let factorChanged = fit?.factor != webFits[provider]?.factor
        webFits[provider] = fit
        rateEstimates[provider] = rate
        saveCalibration()

        if let delta = inferred, events[delta.key] == nil, delta.cost >= 0.25 {
            let recentlySynced = evs.values.contains {
                $0.provider == provider && $0.source == .remote && $0.inferredCost == nil
                    && abs($0.ts.timeIntervalSince(delta.ts)) < 600
            }
            if recentlySynced { return }
            let e = UsageEvent(
                key: delta.key, ts: delta.ts, provider: provider, source: .remote,
                model: "Usage distant (quota)", input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cacheWrite1h: 0,
                inferredCost: delta.cost
            )
            events[e.key] = e
            appendJSONL(e, to: AppPaths.remoteEvents)
            scheduleRecompute()
        } else if factorChanged {
            scheduleRecompute()
        }
    }

    private func loadCalibration() {
        if let data = try? Data(contentsOf: AppPaths.calibrationFile),
           let c = try? decoder.decode(CalibrationStore.self, from: data) {
            calibration = c
            for p in Provider.allCases {
                if let f = c[p].fit() { webFits[p] = f }
                rateEstimates[p] = c[p].rateEstimate(provider: p, plan: limits[p]?.plan)
            }
        }
    }

    private func saveCalibration() {
        if let data = try? encoder.encode(calibration) { try? data.write(to: AppPaths.calibrationFile, options: .atomic) }
    }

    func resetCalibration(for provider: Provider) {
        calibration[provider] = Calibration()
        webFits[provider] = nil
        rateEstimates[provider] = calibration[provider].rateEstimate(provider: provider, plan: limits[provider]?.plan)
        saveCalibration()
        scheduleRecompute()
    }

    func handleWeb(_ msg: [String: Any]) {
        guard let kind = msg["kind"] as? String else { return }
        if let v = msg["extVersion"] as? String, !v.isEmpty { extensionVersion = v }
        switch kind {
        case "ping", "active": extensionLastSeen = Date()
        case "usage":
            extensionLastSeen = Date()
            ingestWebUsage(msg)
        case "limits":
            extensionLastSeen = Date()
            ingestWebLimits(msg)
        default: break
        }
    }

    private func ingestWebUsage(_ m: [String: Any]) {
        guard let pStr = m["provider"] as? String, let provider = Provider(rawValue: pStr) else { return }
        let id = (m["id"] as? String) ?? UUID().uuidString
        guard events["w:" + id] == nil else { return }
        let conv = (m["conv"] as? String) ?? "unknown"
        let convKey = pStr + conv
        let tsMs = (m["ts"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 * 1000
        var model = (m["model"] as? String) ?? ""
        if model.isEmpty { model = provider.defaultWebModel }
        let src: Source = (m["source"] as? String) == "remote" ? .remote : .web

        if src == .web && conv.contains("/code/") { return }

        let e: UsageEvent
        if let tok = m["tokens"] as? [String: Any] {
            let inp = (tok["input"] as? NSNumber)?.intValue ?? 0
            let out = (tok["output"] as? NSNumber)?.intValue ?? 0
            let cr = (tok["cacheRead"] as? NSNumber)?.intValue ?? 0
            let cw = (tok["cacheWrite"] as? NSNumber)?.intValue ?? 0
            let cw1h = (tok["cacheWrite1h"] as? NSNumber)?.intValue ?? 0
            if cr > 1_500_000 || out > 200_000 { return }
            e = UsageEvent(key: "w:" + id, ts: Date(timeIntervalSince1970: tsMs / 1000), provider: provider,
                           source: src, model: model, input: inp, output: out,
                           cacheRead: cr, cacheWrite: cw, cacheWrite1h: cw1h, conv: convKey, ctx: nil)
        } else {
            let promptChars = (m["promptChars"] as? NSNumber)?.doubleValue ?? 0
            let responseChars = (m["responseChars"] as? NSNumber)?.doubleValue ?? 0
            let newIn = Int(promptChars / 3.5)
            let out = Int(responseChars / 3.5)
            let prev = webContext[convKey] ?? 0
            let ctx = prev + newIn + out
            webContext[convKey] = ctx
            e = UsageEvent(key: "w:" + id, ts: Date(timeIntervalSince1970: tsMs / 1000), provider: provider,
                           source: src, model: model, input: newIn, output: out,
                           cacheRead: prev, cacheWrite: 0, cacheWrite1h: 0, conv: convKey, ctx: ctx)
        }
        events[e.key] = e
        appendJSONL(e, to: AppPaths.webEvents)
        scheduleRecompute()
    }

    private func ingestWebLimits(_ m: [String: Any]) {
        guard let pStr = m["provider"] as? String, let provider = Provider(rawValue: pStr),
              let arr = m["windows"] as? [[String: Any]] else { return }
        var windows: [LimitWindow] = []
        for w in arr {
            guard let label = w["label"] as? String, let used = (w["usedPercent"] as? NSNumber)?.doubleValue else { continue }
            var reset: Date?
            if let ms = (w["resetsAt"] as? NSNumber)?.doubleValue { reset = Date(timeIntervalSince1970: ms / 1000) }
            else if let s = w["resetsAt"] as? String { reset = parseISODate(s) }
            windows.append(LimitWindow(label: label, usedPercent: used, resetsAt: reset))
        }
        guard !windows.isEmpty else { return }
        setLimits(provider, ProviderLimits(windows: windows, plan: m["plan"] as? String, updated: Date(), source: "web"))
    }

    // MARK: - Recalcul

    private func scheduleRecompute() {
        recomputeTask?.cancel()
        recomputeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            let list = Array(self.events.values)
            var factors: [Provider: Double] = [:]
            for (p, fit) in self.webFits { factors[p] = fit.factor }
            let snap = await Task.detached(priority: .userInitiated) { SnapshotBuilder.build(events: list, webFactor: factors) }.value
            guard !Task.isCancelled else { return }
            self.snapshot = snap
            self.lastUpdate = Date()
        }
    }

    func forceRecompute() { scheduleRecompute() }

    // MARK: - Persistance

    private func loadWebEvents() { loadJSONL(AppPaths.webEvents, trackContext: true) }
    private func loadRemoteEvents() { loadJSONL(AppPaths.remoteEvents, trackContext: false) }

    private func loadJSONL(_ url: URL, trackContext: Bool) {
        guard let data = try? Data(contentsOf: url) else { return }
        var loaded: [UsageEvent] = []
        for line in data.split(separator: 0x0A) where line.count > 2 {
            if let e = try? decoder.decode(UsageEvent.self, from: Data(line)) { loaded.append(e) }
        }
        loaded.sort { $0.ts < $1.ts }
        let hasDeduplicatedCCW = loaded.contains { $0.key.hasPrefix("w:ccw2:") }
        for e in loaded {
            if hasDeduplicatedCCW && e.key.hasPrefix("w:ccw:") { continue }
            if !SnapshotBuilder.isValidEvent(e) { continue }
            events[e.key] = e
            if trackContext, let c = e.conv, let x = e.ctx { webContext[c] = x }
        }
    }

    private func appendJSONL(_ e: UsageEvent, to url: URL) {
        guard var data = try? encoder.encode(e) else { return }
        data.append(0x0A)
        if let fh = try? FileHandle(forWritingTo: url) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func loadLimits() {
        if let data = try? Data(contentsOf: AppPaths.limitsFile),
           let l = try? decoder.decode([String: ProviderLimits].self, from: data) {
            for (k, v) in l { if let p = Provider(rawValue: k) { limits[p] = v } }
        }
    }

    private func saveLimits() {
        var dict: [String: ProviderLimits] = [:]
        for (k, v) in limits { dict[k.rawValue] = v }
        if let data = try? encoder.encode(dict) { try? data.write(to: AppPaths.limitsFile, options: .atomic) }
    }

    private func loadAccountsLimits() {
        if let data = try? Data(contentsOf: AppPaths.accountsLimitsFile),
           let raw = try? decoder.decode([String: [AccountLimitsSnapshot]].self, from: data) {
            for (k, v) in raw { if let p = Provider(rawValue: k) { accountLimits[p] = v } }
        }
    }

    private func saveAccountsLimits() {
        var dict: [String: [AccountLimitsSnapshot]] = [:]
        for (k, v) in accountLimits { dict[k.rawValue] = v }
        if let data = try? encoder.encode(dict) { try? data.write(to: AppPaths.accountsLimitsFile, options: .atomic) }
    }
}

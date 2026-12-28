import Foundation
import SwiftUI

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshot = Snapshot.empty
    @Published private(set) var limits: [Provider: ProviderLimits] = [:]
    @Published private(set) var accountLimits: [Provider: [AccountLimitsSnapshot]] = [:]
    @Published private(set) var extensionLastSeen: Date?
    @Published private(set) var extensionVersion: String?
    @Published var hasClaudeCookie: Bool = ClaudeCookieStore.isConfigured
    @Published var claudeAccounts: [SavedClaudeAccount] = ClaudeCookieStore.loadAccounts()
    @Published private(set) var isScanning = true

    /// Version de l'extension livrée avec cette version de l'app.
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
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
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
        for (p, l) in limits {
            calibrateAndInfer(p, l)
        }
        scheduleRecompute()
    }

    func setLimits(_ provider: Provider, _ new: ProviderLimits) {
        if let old = limits[provider], old.updated > new.updated { return }
        limits[provider] = new
        saveLimits()
        lastUpdate = Date()
        QuotaNotifier.shared.observe(provider: provider, limits: new)
        if !isScanning {
            calibrateAndInfer(provider, new)
        }
    }

    func upsertAccountLimits(_ provider: Provider, _ snap: AccountLimitsSnapshot) {
        var list = accountLimits[provider] ?? []
        if let idx = list.firstIndex(where: { $0.id == snap.id }) {
            if list[idx].limits.updated <= snap.limits.updated {
                list[idx] = snap
            }
        } else {
            list.append(snap)
        }
        accountLimits[provider] = list
        saveAccountsLimits()
        if let first = list.first, first.id == snap.id {
            setLimits(provider, snap.limits)
        } else if limits[provider] == nil {
            setLimits(provider, snap.limits)
        }
    }

    func removeAccountLimits(provider: Provider, id: String) {
        var list = accountLimits[provider] ?? []
        list.removeAll { $0.id == id }
        accountLimits[provider] = list
        saveAccountsLimits()
    }

    func reloadClaudeAccounts() {
        claudeAccounts = ClaudeCookieStore.loadAccounts()
        hasClaudeCookie = !claudeAccounts.isEmpty
    }

    /// Un service n'apparaît que s'il a de l'usage sur 30 jours ou une limite déjà entamée.
    func isConnected(_ p: Provider) -> Bool {
        if (snapshot.summaries[.month]?.providers[p]?.totals.all ?? 0) > 0 { return true }
        if (snapshot.summaries[.month]?.providers[p]?.cost ?? 0) > 0 { return true }
        if let accounts = accountLimits[p], !accounts.isEmpty { return true }
        return limits[p]?.windows.contains { $0.effectivePercent() > 0 } ?? false
    }

    /// Réponse JSON read-only pour `GET http://127.0.0.1:47821/status` (scripts / statuslines).
    func statusJSON() -> String {
        let iso = ISO8601DateFormatter()
        var obj: [String: Any] = [
            "app": "llm-helper",
            "updated": iso.string(from: lastUpdate),
        ]
        var costs: [String: Any] = [:]
        for p in Period.allCases {
            let s = snapshot.summaries[p] ?? Summary()
            var byProv: [String: Any] = [:]
            for prov in Provider.allCases {
                guard let ps = s.providers[prov] else { continue }
                byProv[prov.rawValue] = [
                    "cost": (ps.cost * 100).rounded() / 100,
                    "tokens": ps.totals.all,
                ]
            }
            costs[p.rawValue] = [
                "total": (s.total * 100).rounded() / 100,
                "tokens": s.totalTokens,
                "providers": byProv,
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

    // MARK: - Calibration & détection d'usage distant (Claude, Gemini, OpenAI)

    private func trackedWindow(for provider: Provider, in l: ProviderLimits) -> (window: LimitWindow, duration: TimeInterval)? {
        switch provider {
        case .claude:
            if let w = l.windows.first(where: { $0.label.hasPrefix("Session 5") }) {
                return (w, 5 * 3600)
            }
            return nil
        case .gemini:
            if let w = l.windows.first(where: { $0.group == "Gemini" && $0.label.contains("5 h") }) {
                return (w, 5 * 3600)
            }
            if let w = l.windows.first(where: { $0.group == "Gemini" && $0.label.lowercased().contains("semaine") }) {
                return (w, 7 * 86400)
            }
            return nil
        case .openai:
            if let w = l.windows.first(where: { $0.label.hasPrefix("Session") }) {
                return (w, 5 * 3600)
            }
            return nil
        case .mistral:
            return nil
        }
    }

    private func calibrateAndInfer(_ provider: Provider, _ l: ProviderLimits) {
        // Ne pas inférer de faux coûts distants pour Antigravity Gemini tant qu'il n'y a pas d'activité
        // web/API non suivie fiable (les changements de compte / resets génèrent des sauts de %).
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
                case .cli:
                    exact += pricing.cost(of: e)
                case .ide:
                    if provider != .claude { exact += pricing.cost(of: e) }
                case .web:
                    web += pricing.cost(of: e)
                case .remote:
                    if e.inferredCost == nil { exact += pricing.cost(of: e) }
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
            // Vérification anti-double comptage : si des évènements ccw2 (Claude Code Web) ont été synchronisés
            // dans les 10 dernières minutes, on n'infère pas de coût par delta de quota.
            let recentlySynced = evs.values.contains {
                $0.provider == provider && $0.source == .remote && $0.inferredCost == nil
                    && abs($0.ts.timeIntervalSince(delta.ts)) < 600
            }
            if recentlySynced { return }
            let label = provider == .claude ? "Usage distant (quota)" : "Usage distant (quota)"
            let e = UsageEvent(
                key: delta.key,
                ts: delta.ts,
                provider: provider,
                source: .remote,
                model: label,
                input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cacheWrite1h: 0,
                inferredCost: delta.cost
            )
            events[e.key] = e
            appendRemoteEvent(e)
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
        case "ping", "active":
            extensionLastSeen = Date()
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

        // Évite tout double comptage Claude Code Web : seuls les évènements ccw2 (dédupliqués par message.id)
        // issus de la synchro background.js sont acceptés pour les sessions /code/.
        if src == .web && conv.contains("/code/") { return }

        let e: UsageEvent
        if let tok = m["tokens"] as? [String: Any] {
            let inp = (tok["input"] as? NSNumber)?.intValue ?? 0
            let out = (tok["output"] as? NSNumber)?.intValue ?? 0
            let cr = (tok["cacheRead"] as? NSNumber)?.intValue ?? 0
            let cw = (tok["cacheWrite"] as? NSNumber)?.intValue ?? 0
            let cw1h = (tok["cacheWrite1h"] as? NSNumber)?.intValue ?? 0
            // Ignore les objets de résumé cumulatif de session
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
        appendWebEvent(e)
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

    private func loadWebEvents() {
        loadJSONL(AppPaths.webEvents, trackContext: true)
    }

    private func loadRemoteEvents() {
        loadJSONL(AppPaths.remoteEvents, trackContext: false)
    }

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

    private func appendWebEvent(_ e: UsageEvent) {
        appendJSONL(e, to: AppPaths.webEvents)
    }

    private func appendRemoteEvent(_ e: UsageEvent) {
        appendJSONL(e, to: AppPaths.remoteEvents)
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

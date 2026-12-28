import Foundation

// MARK: - Utilitaires

private let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private let isoPlain = ISO8601DateFormatter()

func parseISODate(_ s: String) -> Date? { isoFrac.date(from: s) ?? isoPlain.date(from: s) }

@inline(__always) private func int(_ any: Any?) -> Int { (any as? NSNumber)?.intValue ?? 0 }

/// Lit incrémentalement les nouvelles lignes complètes d'un fichier JSONL.
final class FileTailer {
    private var offsets: [String: UInt64] = [:]

    func readNewLines(_ path: String, _ handler: (Data) -> Void) {
        guard let fh = FileHandle(forReadingAtPath: path) else { return }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        var off = offsets[path] ?? 0
        if size < off { off = 0 }
        if size == off { return }
        try? fh.seek(toOffset: off)
        var carry = Data()
        while true {
            let chunk = (try? fh.read(upToCount: 4 << 20)) ?? Data()
            if chunk.isEmpty { break }
            var buf = carry
            buf.append(chunk)
            guard let lastNL = buf.lastIndex(of: 0x0A) else { carry = buf; continue }
            let complete = buf[buf.startIndex...lastNL]
            carry = lastNL + 1 < buf.endIndex ? Data(buf[(lastNL + 1)...]) : Data()
            for line in complete.split(separator: 0x0A, omittingEmptySubsequences: true) {
                handler(Data(line))
            }
            off += UInt64(complete.count)
        }
        offsets[path] = off
    }

    func setOffset(_ path: String, _ offset: UInt64) {
        offsets[path] = offset
    }

    func offset(for path: String) -> UInt64 {
        offsets[path] ?? 0
    }

    /// Fichiers .jsonl récursifs, les plus récents d'abord. Ignore les fichiers non suivis plus vieux que `maxAgeDays`.
    func files(in roots: [String], maxAgeDays: Int = 40) -> [String] {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(maxAgeDays) * 86400)
        var out: [(String, Date)] = []
        for root in roots {
            let url = URL(fileURLWithPath: (root as NSString).expandingTildeInPath)
            guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                         options: [.skipsHiddenFiles]) else { continue }
            for case let f as URL in en where f.pathExtension == "jsonl" {
                let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard v?.isRegularFile == true, let m = v?.contentModificationDate else { continue }
                if m < cutoff && offsets[f.path] == nil { continue }
                out.append((f.path, m))
            }
        }
        return out.sorted { $0.1 > $1.1 }.map { $0.0 }
    }
}

// MARK: - Claude Code & Claude Desktop (Cowork / Local Agent)

final class ClaudeScanner {
    private let tailer = FileTailer()
    private let needle = Data("\"usage\"".utf8)
    private var seeded: Set<String> = []

    func scan(emit: ([UsageEvent]) -> Void) {
        let roots = [
            "~/.claude/projects",
            "~/.config/claude/projects",
            "~/Library/Application Support/Claude/local-agent-mode-sessions",
            "~/Library/Application Support/Claude/claude-code-sessions",
        ]
        let fm = FileManager.default
        for path in tailer.files(in: roots) {
            let projectName = Self.projectName(from: path)
            let attrs = try? fm.attributesOfItem(atPath: path)
            let mtime = attrs?[.modificationDate] as? Date
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0

            if !seeded.contains(path), let mtime,
               let cached = ScanCache.shared.lookup(path: path, mtime: mtime, size: size) {
                seeded.insert(path)
                tailer.setOffset(path, UInt64(size))
                if !cached.isEmpty {
                    emit(cached.map { var e = $0; if e.project == nil { e.project = projectName }; return e })
                }
                continue
            }

            let wasFromStart = tailer.offset(for: path) == 0
            var events: [UsageEvent] = []
            tailer.readNewLines(path) { line in
                guard line.range(of: needle) != nil,
                      let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let msg = obj["message"] as? [String: Any],
                      let usage = msg["usage"] as? [String: Any],
                      let model = msg["model"] as? String, model != "<synthetic>",
                      let tsStr = (obj["timestamp"] as? String) ?? (obj["_audit_timestamp"] as? String),
                      let ts = parseISODate(tsStr) else { return }
                let mid = (msg["id"] as? String) ?? (obj["uuid"] as? String) ?? UUID().uuidString
                let rid = (obj["requestId"] as? String) ?? ""
                let cwTotal = int(usage["cache_creation_input_tokens"])
                var cw1h = 0
                if let cc = usage["cache_creation"] as? [String: Any] { cw1h = int(cc["ephemeral_1h_input_tokens"]) }
                let cwd = (obj["cwd"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
                events.append(UsageEvent(
                    key: "c:\(mid):\(rid)", ts: ts, provider: .claude, source: .cli, model: model,
                    input: int(usage["input_tokens"]), output: int(usage["output_tokens"]),
                    cacheRead: int(usage["cache_read_input_tokens"]),
                    cacheWrite: max(cwTotal - cw1h, 0), cacheWrite1h: cw1h,
                    project: (cwd?.isEmpty == false ? cwd : projectName)))
            }
            seeded.insert(path)
            if wasFromStart, let mtime {
                ScanCache.shared.store(path: path, mtime: mtime, size: size, events: events)
            }
            if !events.isEmpty { emit(events) }
        }
    }

    private static func projectName(from path: String) -> String? {
        if path.contains("local-agent-mode-sessions") { return "Cowork" }
        let comps = path.split(separator: "/")
        guard let idx = comps.firstIndex(of: "projects"), idx + 1 < comps.count else { return nil }
        let slug = String(comps[idx + 1])
        if let r = slug.range(of: "-Projets-") { return String(slug[r.upperBound...]).replacingOccurrences(of: "-", with: " ") }
        if let r = slug.range(of: "-Projects-") { return String(slug[r.upperBound...]).replacingOccurrences(of: "-", with: " ") }
        if let r = slug.range(of: "-Downloads-") { return String(slug[r.upperBound...]).replacingOccurrences(of: "-", with: " ") }
        let parts = slug.split(separator: "-").filter { !$0.isEmpty }
        return parts.last.map(String.init)
    }

    /// Repli local : lit le dernier relevé de quota enregistré par Claude Desktop (utile si Chrome est fermé).
    func readDesktopLimitsFallback(existing: ProviderLimits?) -> ProviderLimits? {
        let path = ("~/Library/Application Support/Claude/plan-usage-history.json" as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: path),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let samples = root["samples"] as? [[String: Any]],
              let last = samples.last,
              let tMs = (last["t"] as? NSNumber)?.doubleValue,
              let u = last["u"] as? [String: Any] else { return nil }
        let updated = Date(timeIntervalSince1970: tMs / 1000)
        if let ex = existing, ex.updated >= updated { return nil }
        var windows: [LimitWindow] = []
        let now = Date()
        let prev5hReset = existing?.windows.first(where: { $0.label.hasPrefix("Session 5") })?.resetsAt
        let prev7dReset = existing?.windows.first(where: { $0.label == "Semaine" })?.resetsAt
        if let fh = (u["fh"] as? NSNumber)?.doubleValue {
            let r = (prev5hReset != nil && prev5hReset! > now) ? prev5hReset : nil
            windows.append(LimitWindow(label: "Session 5 h", usedPercent: fh, resetsAt: r))
        }
        if let sd = (u["sd"] as? NSNumber)?.doubleValue {
            let r = (prev7dReset != nil && prev7dReset! > now) ? prev7dReset : nil
            windows.append(LimitWindow(label: "Semaine", usedPercent: sd, resetsAt: r))
        }
        guard !windows.isEmpty else { return nil }
        return ProviderLimits(windows: windows, plan: existing?.plan, updated: updated, source: "desktop")
    }
}

// MARK: - Codex CLI

final class CodexScanner {
    private let tailer = FileTailer()
    private var models: [String: String] = [:]
    private(set) var latestLimits: ProviderLimits?

    func scan(emit: ([UsageEvent]) -> Void) {
        let roots = ["~/.codex/sessions", "~/.codex/archived_sessions"]
        for path in tailer.files(in: roots) {
            var events: [UsageEvent] = []
            tailer.readNewLines(path) { line in
                guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
                let type = obj["type"] as? String
                let payload = obj["payload"] as? [String: Any]
                if type == "turn_context", let m = payload?["model"] as? String { models[path] = m; return }
                if type == "session_meta", let m = payload?["model"] as? String { models[path] = m }
                guard type == "event_msg", let p = payload, (p["type"] as? String) == "token_count",
                      let ts = (obj["timestamp"] as? String).flatMap(parseISODate) else { return }

                if let rl = p["rate_limits"] as? [String: Any] { updateLimits(rl, ts: ts) }

                guard let info = p["info"] as? [String: Any],
                      let last = info["last_token_usage"] as? [String: Any] else { return }
                let total = int((info["total_token_usage"] as? [String: Any])?["total_tokens"])
                let cached = int(last["cached_input_tokens"])
                let input = max(int(last["input_tokens"]) - cached, 0)
                events.append(UsageEvent(
                    key: "x:\(path):\(total)", ts: ts, provider: .openai, source: .cli,
                    model: models[path] ?? "gpt-5-codex",
                    input: input, output: int(last["output_tokens"]),
                    cacheRead: cached, cacheWrite: 0, cacheWrite1h: 0))
            }
            if !events.isEmpty { emit(events) }
        }
    }

    private func updateLimits(_ rl: [String: Any], ts: Date) {
        var windows: [LimitWindow] = []
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any], let used = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
            let minutes = int(w["window_minutes"])
            var reset: Date?
            if let at = (w["resets_at"] as? NSNumber)?.doubleValue { reset = Date(timeIntervalSince1970: at) }
            else if let inS = (w["resets_in_seconds"] as? NSNumber)?.doubleValue { reset = ts.addingTimeInterval(inS) }
            windows.append(LimitWindow(label: windowLabel(minutes: minutes, fallback: key == "primary" ? "Session" : "Semaine"),
                                       usedPercent: used, resetsAt: reset))
        }
        guard !windows.isEmpty else { return }
        if latestLimits == nil || ts >= latestLimits!.updated {
            latestLimits = ProviderLimits(windows: windows, plan: rl["plan_type"] as? String, updated: ts, source: "codex")
        }
    }
}

func windowLabel(minutes: Int, fallback: String) -> String {
    switch minutes {
    case 0: return fallback
    case 1..<120: return "Session \(minutes) min"
    case 120...(60 * 24): return "Session \(minutes / 60) h"
    case (60 * 24 + 1)...(60 * 24 * 7): return minutes >= 60 * 24 * 7 ? "Semaine" : "\(minutes / 1440) jours"
    default: return "Mois"
    }
}

// MARK: - Gemini CLI

final class GeminiScanner {
    private var seen: [String: (Date, Int)] = [:]

    func scan(maxAgeDays: Int = 40, emit: ([UsageEvent]) -> Void) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: ("~/.gemini/tmp" as NSString).expandingTildeInPath)
        let cutoff = Date().addingTimeInterval(-Double(maxAgeDays) * 86400)
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        for case let f as URL in en where f.pathExtension == "jsonl" || f.pathExtension == "json" {
            let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mdate = v?.contentModificationDate ?? .distantPast
            if mdate < cutoff && seen[f.path] == nil { continue }
            let sig = (mdate, v?.fileSize ?? 0)
            if let s = seen[f.path], s == sig { continue }
            seen[f.path] = sig
            guard let data = try? Data(contentsOf: f) else { continue }
            var events: [UsageEvent] = []
            func visit(_ o: Any) {
                if let d = o as? [String: Any] {
                    if (d["type"] as? String) == "gemini", let t = d["tokens"] as? [String: Any],
                       let id = d["id"] as? String, let ts = (d["timestamp"] as? String).flatMap(parseISODate) {
                        let cached = int(t["cached"])
                        events.append(UsageEvent(
                            key: "g:\(id)", ts: ts, provider: .gemini, source: .cli,
                            model: (d["model"] as? String) ?? "gemini-2.5-pro",
                            input: max(int(t["input"]) - cached, 0),
                            output: int(t["output"]) + int(t["thoughts"]) + int(t["tool"]),
                            cacheRead: cached, cacheWrite: 0, cacheWrite1h: 0))
                    }
                    for v in d.values { visit(v) }
                } else if let a = o as? [Any] {
                    for v in a { visit(v) }
                }
            }
            if f.pathExtension == "jsonl" {
                for line in data.split(separator: 0x0A) where line.count > 2 {
                    if let o = try? JSONSerialization.jsonObject(with: Data(line)) { visit(o) }
                }
            } else if let o = try? JSONSerialization.jsonObject(with: data) {
                visit(o)
            }
            if !events.isEmpty { emit(events) }
        }
    }
}

// MARK: - Autres outils locaux (OpenCode, Cline / Roo Code)

final class ExtraToolsScanner {
    private var seen: [String: (Date, Int)] = [:]

    private static func providerFor(model: String, hint: String = "") -> Provider {
        let s = (hint + " " + model).lowercased()
        if s.contains("claude") || s.contains("anthropic") { return .claude }
        if s.contains("gemini") || s.contains("google") { return .gemini }
        if s.contains("mistral") || s.contains("codestral") || s.contains("magistral") { return .mistral }
        return .openai
    }

    func scan(maxAgeDays: Int = 40, emit: ([UsageEvent]) -> Void) {
        let cutoff = Date().addingTimeInterval(-Double(maxAgeDays) * 86400)
        scanOpenCode(cutoff: cutoff, emit: emit)
        scanCline(cutoff: cutoff, emit: emit)
    }

    private func scanOpenCode(cutoff: Date, emit: ([UsageEvent]) -> Void) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: ("~/.local/share/opencode/storage/message" as NSString).expandingTildeInPath)
        guard fm.fileExists(atPath: root.path),
              let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        var batch: [UsageEvent] = []
        for case let f as URL in en where f.pathExtension == "json" {
            let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mdate = v?.contentModificationDate ?? .distantPast
            if mdate < cutoff && seen[f.path] == nil { continue }
            let sig = (mdate, v?.fileSize ?? 0)
            if let s = seen[f.path], s == sig { continue }
            seen[f.path] = sig
            guard let data = try? Data(contentsOf: f),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tok = obj["tokens"] as? [String: Any],
                  let id = obj["id"] as? String else { continue }
            let inp = int(tok["input"]), out = int(tok["output"])
            let cache = tok["cache"] as? [String: Any]
            let cr = int(cache?["read"]), cw = int(cache?["write"])
            guard inp + out + cr + cw > 0 else { continue }
            let model = (obj["modelID"] as? String) ?? "unknown"
            let hint = (obj["providerID"] as? String) ?? ""
            let tsMs = ((obj["time"] as? [String: Any])?["created"] as? NSNumber)?.doubleValue
            let ts = tsMs.map { Date(timeIntervalSince1970: $0 > 1e12 ? $0 / 1000 : $0) } ?? mdate
            batch.append(UsageEvent(
                key: "oc:\(id)", ts: ts, provider: Self.providerFor(model: model, hint: hint),
                source: .cli, model: model, input: inp, output: out,
                cacheRead: cr, cacheWrite: cw, cacheWrite1h: 0))
        }
        if !batch.isEmpty { emit(batch) }
    }

    private func scanCline(cutoff: Date, emit: ([UsageEvent]) -> Void) {
        let fm = FileManager.default
        let roots = [
            "~/Library/Application Support/Code/User/globalStorage/saoudrizwan.claude-dev/tasks",
            "~/Library/Application Support/Code/User/globalStorage/rooveterinaryinc.roo-cline/tasks",
            "~/Library/Application Support/Cursor/User/globalStorage/saoudrizwan.claude-dev/tasks",
        ]
        for r in roots {
            let root = URL(fileURLWithPath: (r as NSString).expandingTildeInPath)
            guard fm.fileExists(atPath: root.path),
                  let tasks = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for taskDir in tasks {
                let uiFile = taskDir.appendingPathComponent("ui_messages.json")
                guard let v = try? uiFile.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
                let mdate = v.contentModificationDate ?? .distantPast
                if mdate < cutoff && seen[uiFile.path] == nil { continue }
                let sig = (mdate, v.fileSize ?? 0)
                if let s = seen[uiFile.path], s == sig { continue }
                seen[uiFile.path] = sig
                guard let data = try? Data(contentsOf: uiFile),
                      let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { continue }
                var batch: [UsageEvent] = []
                let tid = taskDir.lastPathComponent
                for (i, item) in arr.enumerated() where (item["say"] as? String) == "api_req_started" {
                    guard let textStr = item["text"] as? String,
                          let td = textStr.data(using: .utf8),
                          let info = (try? JSONSerialization.jsonObject(with: td)) as? [String: Any] else { continue }
                    let inp = int(info["tokensIn"]), out = int(info["tokensOut"])
                    let cr = int(info["cacheReads"]), cw = int(info["cacheWrites"])
                    let cost = (info["cost"] as? NSNumber)?.doubleValue
                    guard inp + out + cr + cw > 0 || (cost ?? 0) > 0 else { continue }
                    let tsMs = (item["ts"] as? NSNumber)?.doubleValue
                    let ts = tsMs.map { Date(timeIntervalSince1970: $0 > 1e12 ? $0 / 1000 : $0) } ?? mdate
                    let model = (info["model"] as? String) ?? "claude-sonnet-5-5"
                    batch.append(UsageEvent(
                        key: "cl:\(tid):\(i)", ts: ts, provider: Self.providerFor(model: model),
                        source: .ide, model: model, input: inp, output: out,
                        cacheRead: cr, cacheWrite: cw, cacheWrite1h: 0,
                        inferredCost: (inp + out + cr + cw == 0) ? cost : nil))
                }
                if !batch.isEmpty { emit(batch) }
            }
        }
    }
}

// MARK: - Agrégation

enum SnapshotBuilder {
    private static let monthFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "MMM yyyy"
        return f
    }()

    /// Filtre défensif : exclut les anciens doublons / résumés cumulatifs de session Claude Code Web
    /// qui pouvaient gonfler artificiellement les coûts.
    static func isValidEvent(_ e: UsageEvent) -> Bool {
        if e.source == .web, let c = e.conv, c.contains("/code/") { return false }
        if e.key.hasPrefix("w:"), e.inferredCost == nil {
            if e.cacheRead > 1_500_000 || e.output > 200_000 { return false }
        }
        return true
    }

    static func build(events: [UsageEvent], webFactor: [Provider: Double] = [:], now: Date = Date()) -> Snapshot {
        let pricing = PricingBook.shared
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)
        let yesterdayStart = cal.date(byAdding: .day, value: -1, to: todayStart)!
        let dailyStart = cal.date(byAdding: .day, value: -29, to: todayStart)!
        let thisMonthStart = cal.date(from: cal.dateComponents([.year, .month], from: now))!
        let monthlyStart = cal.date(byAdding: .month, value: -11, to: thisMonthStart)!

        let ranges = Period.allCases.map { ($0, $0.range(now: now)) }
        var snap = Snapshot()
        var perModel: [Period: [String: ModelStat]] = [:]
        var perProject: [Period: [String: ProjectStat]] = [:]

        var hourlyTodayCost: [Provider: [Int: Double]] = [:]
        var hourlyTodayTok: [Provider: [Int: Int]] = [:]
        var hourlyYestCost: [Provider: [Int: Double]] = [:]
        var hourlyYestTok: [Provider: [Int: Int]] = [:]
        var dailyCost: [Provider: [Date: Double]] = [:]
        var dailyTokens: [Provider: [Date: Int]] = [:]
        var monthlyCost: [Provider: [Date: Double]] = [:]
        var monthlyTokens: [Provider: [Date: Int]] = [:]
        var monthlyTotals: [Provider: (cost: Double, tokens: Int)] = [:]
        var thisMonthTotal = 0.0

        for e in events where isValidEvent(e) {
            let cost = pricing.cost(of: e) * (e.source == .web ? (webFactor[e.provider] ?? 1) : 1)
            let savings = pricing.cacheSavings(of: e)
            for (period, (start, end)) in ranges where e.ts >= start && e.ts < end {
                var s = snap.summaries[period, default: Summary()]
                var ps = s.providers[e.provider, default: ProviderSummary()]
                ps.totals.add(e)
                ps.cost += cost
                ps.cacheSavings += savings
                switch e.source {
                case .cli, .ide: ps.cliCost += cost; ps.cliTokens += e.totalTokens
                case .web: ps.webCost += cost; ps.webTokens += e.totalTokens
                case .remote: ps.remoteCost += cost; ps.remoteTokens += e.totalTokens
                }
                if ps.last == nil || e.ts > ps.last! { ps.last = e.ts }
                s.providers[e.provider] = ps
                snap.summaries[period] = s

                let mk = e.provider.rawValue + "|" + e.model
                var ms = perModel[period, default: [:]][mk] ?? ModelStat(provider: e.provider, model: e.model)
                ms.totals.add(e)
                ms.cost += cost
                perModel[period, default: [:]][mk] = ms

                let projName: String = {
                    if let p = e.project, !p.isEmpty { return p }
                    switch e.source {
                    case .ide: return e.provider == .gemini ? "Antigravity" : "IDE"
                    case .web: return "\(e.provider.shortName) Web"
                    case .remote: return "Claude Code Web"
                    case .cli: return "\(e.provider.shortName) CLI"
                    }
                }()
                var pr = perProject[period, default: [:]][projName] ?? ProjectStat(name: projName)
                pr.tokens += e.totalTokens
                pr.cost += cost
                pr.providers.insert(e.provider)
                perProject[period, default: [:]][projName] = pr
            }

            if e.ts >= thisMonthStart {
                thisMonthTotal += cost
            }

            if e.ts >= todayStart && e.ts < cal.date(byAdding: .day, value: 1, to: todayStart)! {
                let h = cal.component(.hour, from: e.ts)
                hourlyTodayCost[e.provider, default: [:]][h, default: 0] += cost
                hourlyTodayTok[e.provider, default: [:]][h, default: 0] += e.totalTokens
            } else if e.ts >= yesterdayStart && e.ts < todayStart {
                let h = cal.component(.hour, from: e.ts)
                hourlyYestCost[e.provider, default: [:]][h, default: 0] += cost
                hourlyYestTok[e.provider, default: [:]][h, default: 0] += e.totalTokens
            }
            if e.ts >= dailyStart {
                let d = cal.startOfDay(for: e.ts)
                dailyCost[e.provider, default: [:]][d, default: 0] += cost
                dailyTokens[e.provider, default: [:]][d, default: 0] += e.totalTokens
            }
            if e.ts >= monthlyStart {
                let m = cal.date(from: cal.dateComponents([.year, .month], from: e.ts))!
                monthlyCost[e.provider, default: [:]][m, default: 0] += cost
                monthlyTokens[e.provider, default: [:]][m, default: 0] += e.totalTokens
                var mt = monthlyTotals[e.provider] ?? (0, 0)
                mt.cost += cost
                mt.tokens += e.totalTokens
                monthlyTotals[e.provider] = mt
            }
        }

        for (period, models) in perModel {
            for (_, ms) in models {
                snap.summaries[period]?.providers[ms.provider]?.models.append(ms)
            }
            for p in Provider.allCases {
                snap.summaries[period]?.providers[p]?.models.sort { $0.cost > $1.cost }
            }
        }
        for (period, projects) in perProject {
            snap.summaries[period]?.projects = projects.values.sorted { $0.cost > $1.cost }
        }
        snap.thisMonthCost = thisMonthTotal
        for p in Provider.allCases {
            snap.hourlyToday[p] = (0..<24).map { h in
                ChartBucket(id: "t\(h)", label: "\(h) h", cost: hourlyTodayCost[p]?[h] ?? 0, tokens: hourlyTodayTok[p]?[h] ?? 0)
            }
            snap.hourlyYesterday[p] = (0..<24).map { h in
                ChartBucket(id: "y\(h)", label: "Hier \(h) h", cost: hourlyYestCost[p]?[h] ?? 0, tokens: hourlyYestTok[p]?[h] ?? 0)
            }
            var arr: [DayCost] = []
            for i in 0..<30 {
                let d = cal.date(byAdding: .day, value: i, to: dailyStart)!
                arr.append(DayCost(day: d, cost: dailyCost[p]?[d] ?? 0, tokens: dailyTokens[p]?[d] ?? 0))
            }
            snap.daily[p] = arr

            snap.monthly[p] = (0..<12).map { i in
                let m = cal.date(byAdding: .month, value: i, to: monthlyStart)!
                return ChartBucket(id: "m\(i)", label: monthFmt.string(from: m), cost: monthlyCost[p]?[m] ?? 0, tokens: monthlyTokens[p]?[m] ?? 0)
            }
        }
        snap.monthlyAllTotal = monthlyTotals
        for period in Period.allCases where snap.summaries[period] == nil { snap.summaries[period] = Summary() }
        return snap
    }
}

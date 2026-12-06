import Foundation
import SQLite3

/// Lit l'usage d'Antigravity dans ses conversations locales (~/.gemini/antigravity/conversations/*.db).
/// Chaque génération du modèle est une ligne `gen_metadata` (protobuf) avec le modèle et les compteurs de tokens ;
/// la date vient de l'étape correspondante dans `steps`. Seuls des nombres sont lus, jamais le contenu des échanges.
final class AntigravityScanner {
    private struct Seen { var mtime: Date; var size: Int; var lastIdx: Int64 }
    private var seen: [String: Seen] = [:]

    // MARK: - Protobuf minimal (un niveau à la fois, sans copier les gros blocs)

    private struct Field { var number: Int; var varint: UInt64; var range: Range<Int>? }

    private static func fields(_ d: Data, _ r: Range<Int>) -> [Field] {
        var out: [Field] = []
        var i = r.lowerBound
        func varint() -> UInt64? {
            var v: UInt64 = 0, s: UInt64 = 0
            while i < r.upperBound {
                let b = d[d.startIndex + i]; i += 1
                v |= UInt64(b & 0x7f) << s
                if b < 0x80 { return v }
                s += 7
                if s > 63 { return nil }
            }
            return nil
        }
        while i < r.upperBound {
            guard let key = varint() else { break }
            let num = Int(key >> 3)
            switch key & 7 {
            case 0: guard let v = varint() else { return out }; out.append(Field(number: num, varint: v, range: nil))
            case 2:
                guard let l = varint(), i + Int(l) <= r.upperBound else { return out }
                out.append(Field(number: num, varint: 0, range: i..<(i + Int(l)))); i += Int(l)
            case 1: i += 8
            case 5: i += 4
            default: return out
            }
        }
        return out
    }

    private static func string(_ d: Data, _ r: Range<Int>) -> String {
        String(decoding: d[(d.startIndex + r.lowerBound)..<(d.startIndex + r.upperBound)], as: UTF8.self)
    }

    private struct Gen { var model: String; var input: Int; var output: Int; var cacheRead: Int; var stepIndex: Int?; var cascade: String? }

    private static func parseGen(_ d: Data) -> Gen? {
        let whole = 0..<d.count
        guard let f1 = fields(d, whole).first(where: { $0.number == 1 })?.range else { return nil }
        var model = "", input = 0, output = 0, cacheRead = 0
        var step: Int?, cascade: String?
        var haveUsage = false
        for f in fields(d, f1) {
            guard let r = f.range else { continue }
            switch f.number {
            case 4:   // compteurs : 2 = entrée, 3 = sortie, 5 = cache lu
                for u in fields(d, r) where u.range == nil {
                    switch u.number {
                    case 2: input = Int(u.varint); haveUsage = true
                    case 3: output = Int(u.varint); haveUsage = true
                    case 5: cacheRead = Int(u.varint)
                    default: break
                    }
                }
            case 19: model = string(d, r)
            case 20:
                let kv = fields(d, r)
                if let k = kv.first(where: { $0.number == 1 })?.range, let v = kv.first(where: { $0.number == 2 })?.range {
                    switch string(d, k) {
                    case "last_step_index": step = Int(string(d, v))
                    case "cascade_id": cascade = string(d, v)
                    default: break
                    }
                }
            default: break
            }
        }
        guard haveUsage, !model.isEmpty else { return nil }
        return Gen(model: model, input: input, output: output, cacheRead: cacheRead, stepIndex: step, cascade: cascade)
    }

    /// Secondes epoch de l'étape (métadonnées : champ 1 = Timestamp).
    private static func stepTime(_ blob: Data) -> Date? {
        guard let ts = fields(blob, 0..<blob.count).first(where: { $0.number == 1 })?.range,
              let sec = fields(blob, ts).first(where: { $0.number == 1 && $0.range == nil }) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(sec.varint))
    }

    private static func baseModel(_ m: String) -> String {
        var s = m.lowercased()
        for suf in ["-xhigh", "-high", "-medium", "-low", "-h", "-m", "-l"] where s.hasSuffix(suf) {
            s.removeLast(suf.count); break
        }
        return s
    }

    // MARK: - Scan

    func scan(maxAgeDays: Int = 40, emit: ([UsageEvent]) -> Void) {
        let dir = ("~/.gemini/antigravity/conversations" as NSString).expandingTildeInPath
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        let cutoff = Date().addingTimeInterval(-Double(maxAgeDays) * 86400)
        for name in names where name.hasSuffix(".db") {
            let path = dir + "/" + name
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date, mtime > cutoff else { continue }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            let prev = seen[path]
            if let p = prev, p.mtime == mtime, p.size == size { continue }
            if prev == nil, let cached = ScanCache.shared.lookup(path: path, mtime: mtime, size: size) {
                let maxIdx = cached.compactMap { Int64($0.key.split(separator: ":").last ?? "") }.max() ?? -1
                seen[path] = Seen(mtime: mtime, size: size, lastIdx: maxIdx)
                if !cached.isEmpty { emit(cached) }
                continue
            }
            let (events, last) = readDB(path, name: String(name.dropLast(3)), after: prev?.lastIdx ?? -1, fileDate: mtime)
            seen[path] = Seen(mtime: mtime, size: size, lastIdx: max(last, prev?.lastIdx ?? -1))
            if prev == nil {
                ScanCache.shared.store(path: path, mtime: mtime, size: size, events: events)
            }
            if !events.isEmpty { emit(events) }
        }
    }

    private func readDB(_ path: String, name: String, after: Int64, fileDate: Date) -> ([UsageEvent], Int64) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return ([], after) }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT idx, data FROM gen_metadata WHERE idx > ? ORDER BY idx", -1, &stmt, nil) == SQLITE_OK else { return ([], after) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, after)

        var stepStmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT metadata FROM steps WHERE idx = ?", -1, &stepStmt, nil)
        defer { sqlite3_finalize(stepStmt) }

        var events: [UsageEvent] = []
        var last = after
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idx = sqlite3_column_int64(stmt, 0)
            last = max(last, idx)
            guard let p = sqlite3_column_blob(stmt, 1) else { continue }
            let data = Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 1)))
            guard let g = Self.parseGen(data), g.input + g.output + g.cacheRead > 0 else { continue }

            var ts = fileDate
            if let s = g.stepIndex, let stepStmt {
                sqlite3_reset(stepStmt)
                sqlite3_bind_int64(stepStmt, 1, Int64(s))
                if sqlite3_step(stepStmt) == SQLITE_ROW, let bp = sqlite3_column_blob(stepStmt, 0) {
                    let blob = Data(bytes: bp, count: Int(sqlite3_column_bytes(stepStmt, 0)))
                    if let t = Self.stepTime(blob) { ts = t }
                }
            }
            let lower = g.model.lowercased()
            let provider: Provider
            if lower.contains("claude") { provider = .claude }
            else if lower.contains("gpt") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.contains("codex") { provider = .openai }
            else if lower.contains("mistral") || lower.contains("codestral") || lower.contains("magistral") { provider = .mistral }
            else { provider = .gemini }
            events.append(UsageEvent(key: "a:\(name):\(idx)", ts: ts, provider: provider, source: .ide,
                                     model: Self.baseModel(g.model), input: g.input, output: g.output,
                                     cacheRead: g.cacheRead, cacheWrite: 0, cacheWrite1h: 0))
        }
        return (events, last)
    }
}

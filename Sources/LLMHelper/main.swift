import AppKit
import Foundation

if CommandLine.arguments.contains("--selftest-calibration") { exit(CalibrationSelfTest.run() ? 0 : 1) }

// Mode rapport (vérification en ligne de commande) : `LLMHelper --report`
if CommandLine.arguments.contains("--report") {
    let events = NSMutableArray()
    var all: [UsageEvent] = []
    _ = events
    let emit: ([UsageEvent]) -> Void = { all.append(contentsOf: $0) }
    let t0 = Date()
    ClaudeScanner().scan(emit: emit)
    let codex = CodexScanner()
    codex.scan(emit: emit)
    GeminiScanner().scan(emit: emit)
    AntigravityScanner().scan(emit: emit)
    ExtraToolsScanner().scan(emit: emit)
    ScanCache.shared.flushIfNeeded()
    var dedup: [String: UsageEvent] = [:]
    for e in all { dedup[e.key] = e }
    let snap = SnapshotBuilder.build(events: Array(dedup.values))
    print("Scan: \(dedup.count) évènements en \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
    for period in Period.allCases {
        let s = snap.summaries[period] ?? Summary()
        print("\n== \(period.title) : \(Fmt.cost(s.total))")
        for p in Provider.allCases {
            guard let ps = s.providers[p] else { continue }
            print("  \(p.shortName): \(Fmt.cost(ps.cost))  tokens=\(Fmt.tokens(ps.totals.all))  (in \(Fmt.tokens(ps.totals.input)), out \(Fmt.tokens(ps.totals.output)), cacheR \(Fmt.tokens(ps.totals.cacheRead)), cacheW \(Fmt.tokens(ps.totals.cacheWrite)))")
            for m in ps.models.prefix(8) { print("     - \(m.model): \(Fmt.cost(m.cost))  [in \(m.totals.input) out \(m.totals.output) cr \(m.totals.cacheRead) cw \(m.totals.cacheWrite)]") }
        }
    }
    if CommandLine.arguments.contains("--rates") {
        for m in ["claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-haiku-5-5"] {
            let r = PricingBook.shared.rates(model: m, provider: .claude)
            print(String(format: "%@ : in %.2f out %.2f cacheR %.3f cacheW %.2f cacheW1h %.2f  ($/M)", m, r.input * 1e6, r.output * 1e6, r.cacheRead * 1e6, r.cacheWrite * 1e6, r.cacheWrite1h * 1e6))
        }
    }
    if let l = codex.latestLimits { print("\nCodex limites:", l.windows.map { "\($0.label) \($0.usedPercent)%" }) }
    exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

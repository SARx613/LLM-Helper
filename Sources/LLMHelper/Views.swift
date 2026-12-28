import SwiftUI
import Charts

// MARK: - Actions exposées à l'UI

@MainActor
final class AppActions: ObservableObject {
    var installExtension: () -> Void = {}
    var saveClaudeAccount: (String, String) async -> Result<ProviderLimits, Error> = { _, _ in .failure(ClaudeCookieError.invalidResponse) }
    var removeClaudeAccount: (String) -> Void = { _ in }
    var removeAccountSnapshot: (Provider, String) -> Void = { _, _ in }
    var openDataFolder: () -> Void = {}
    var toggleLaunchAtLogin: () -> Void = {}
    var isLaunchAtLogin: () -> Bool = { false }
    var toggleNotifications: () -> Void = {}
    var isNotificationsEnabled: () -> Bool = { true }
    var refresh: () -> Void = {}
    var checkUpdates: () -> Void = {}
    var quit: () -> Void = {}
}

// MARK: - Vue principale

private struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct PopoverView: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var awake: AwakeManager
    @EnvironmentObject var actions: AppActions
    @EnvironmentObject var updater: AppUpdater
    @State private var period: Period = .today
    @State private var expanded: Set<Provider> = []
    @State private var contentHeight: CGFloat = 600
    @State private var showCookieSetup = false

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 11) {
                header
                if updater.availableVersion != nil || updater.isUpdating {
                    updateBanner
                } else if let msg = updater.statusMessage ?? updater.errorMessage {
                    updateInfoBanner(msg, isError: updater.errorMessage != nil)
                }
                let hasClaudeLive = store.hasClaudeCookie || store.limits[.claude]?.source == "oauth"
                if showCookieSetup {
                    ClaudeCookieSetupCard(isPresented: $showCookieSetup)
                } else if !hasClaudeLive && (store.extensionLastSeen == nil || Date().timeIntervalSince(store.extensionLastSeen!) > 300) {
                    extensionBanner
                } else if !hasClaudeLive && store.extensionNeedsReload {
                    extensionReloadBanner
                }
                CostCard(period: $period)
                AwakeCard()
                ForEach(Provider.allCases.filter { store.isConnected($0) }) { p in
                    ProviderCard(provider: p, period: period, isExpanded: expanded.contains(p), openAccounts: {
                        if p == .claude {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { showCookieSetup = true }
                        }
                    }) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            if expanded.contains(p) { expanded.remove(p) } else { expanded.insert(p) }
                        }
                    }
                }
                footer
            }
            .padding(14)
            .background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
        }
        .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
        .frame(width: 396, height: min(contentHeight, (NSScreen.main?.visibleFrame.height ?? 800) - 40))
        .background(.regularMaterial)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("LLM Helper").font(.system(.headline, design: .rounded))
            Spacer()
            if store.isScanning {
                ProgressView().controlSize(.small)
                Text("Analyse…").font(.caption).foregroundStyle(.secondary)
            } else {
                Circle().fill(.green).frame(width: 6, height: 6)
                Text("Live").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                actions.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(store.isRefreshing ? Color.accentColor : .secondary)
                    .rotationEffect(.degrees(store.isRefreshing ? 360 : 0))
                    .animation(store.isRefreshing ? .linear(duration: 0.7).repeatForever(autoreverses: false) : .default, value: store.isRefreshing)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Actualiser maintenant (logs locaux, quotas Antigravity, OAuth Claude et extension)")
            .disabled(store.isRefreshing)
            Menu {
                Button("Actualiser") { actions.refresh() }
                Button("Vérifier les mises à jour (v\(updater.currentVersion))") { actions.checkUpdates() }
                Divider()
                Button(actions.isLaunchAtLogin() ? "✓ Lancer au démarrage" : "Lancer au démarrage") { actions.toggleLaunchAtLogin() }
                Button(actions.isNotificationsEnabled() ? "✓ Alertes de quota" : "Alertes de quota") { actions.toggleNotifications() }
                Button(store.hasClaudeCookie ? "Comptes Claude (\(store.claudeAccounts.count))…" : "Ajouter un compte Claude…") {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { showCookieSetup.toggle() }
                }
                Button("Extension navigateur…") { actions.installExtension() }
                Button("Ouvrir le dossier de données") { actions.openDataFolder() }
                Divider()
                Button("Quitter LLM Helper") { actions.quit() }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 15)).foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var updateBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mise à jour disponible (v\(updater.availableVersion ?? ""))")
                    .font(.system(.caption, weight: .semibold))
                if let status = updater.statusMessage {
                    Text(status).font(.caption2).foregroundStyle(.secondary)
                } else if let notes = updater.releaseNotes, !notes.isEmpty {
                    Text(notes).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                } else {
                    Text("Une nouvelle version de LLM Helper est prête à être installée.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if updater.isUpdating {
                ProgressView().controlSize(.small)
            } else {
                Button("Mettre à jour") { updater.installUpdate() }
                    .controlSize(.small).buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.14)))
    }

    private func updateInfoBanner(_ text: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .red : .green)
            Text(text).font(.caption2).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill((isError ? Color.red : Color.green).opacity(0.1)))
    }

    private var extensionBanner: some View {
        HStack(spacing: 10) {
            ClaudeLogoView(size: 16).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Quotas Claude en direct").font(.system(.caption, weight: .semibold))
                Text("Connecte un cookie claude.ai (ou garde Claude Code connecté). Gemini est lu via Antigravity.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button("Configurer") {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { showCookieSetup = true }
            }
            .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.12)))
    }

    private var extensionReloadBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Extension navigateur à recharger (v\(UsageStore.bundledExtensionVersion))")
                    .font(.system(.caption, weight: .semibold))
                Text("Clique sur « Ouvrir » puis sur ↻ de LLM Helper Bridge (chats web Gemini / ChatGPT / Claude).")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button("Ouvrir") { actions.installExtension() }
                .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.12)))
    }

    private var footer: some View {
        HStack(spacing: 4) {
            Text("Équivalent tarifs API · Clic droit icône barre de menus = Capot fermé · \(PricingBook.sourceNote).")
                .font(.system(size: 9.5)).foregroundStyle(.tertiary)
            Spacer()
        }
    }
}

// MARK: - Carte coût + donut

struct CostCard: View {
    @EnvironmentObject var store: UsageStore
    @Binding var period: Period
    @State private var showTokens = false

    private var summary: Summary { store.snapshot.summaries[period] ?? Summary() }

    private struct Slice: Identifiable {
        let provider: Provider
        let value: Double
        var id: String { provider.rawValue }
    }

    private var slices: [Slice] {
        Provider.allCases.compactMap { p in
            let v: Double = showTokens
                ? Double(summary.providers[p]?.totals.all ?? 0)
                : (summary.providers[p]?.cost ?? 0)
            return v > 0 ? Slice(provider: p, value: v) : nil
        }
    }

    var body: some View {
        VStack(spacing: 13) {
            HStack(spacing: 5) {
                Text(showTokens ? "Tokens consommés" : "Coût équivalent API")
                    .font(.system(.subheadline, weight: .semibold))
                Image(systemName: "info.circle").font(.caption).foregroundStyle(.tertiary)
                    .help(showTokens
                          ? "Total des tokens (entrée, sortie et cache). Clique sur le rond pour revenir en $."
                          : "Ce que coûteraient tes tokens facturés à l'usage via l'API. Clique sur le rond pour voir les tokens.")
                Spacer()
            }
            PeriodPicker(period: $period)
            HStack(spacing: 18) {
                donut
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Provider.allCases.filter { store.isConnected($0) }) { p in
                        let cost = summary.providers[p]?.cost ?? 0
                        let toks = summary.providers[p]?.totals.all ?? 0
                        let active = showTokens ? toks > 0 : cost > 0
                        HStack(spacing: 7) {
                            Circle().fill(p.color).frame(width: 8, height: 8)
                            Text(p.shortName).font(.system(.callout))
                            Spacer(minLength: 6)
                            Text(showTokens ? Fmt.tokens(toks) : Fmt.cost(cost))
                                .font(.system(.callout, design: .rounded, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(active ? .primary : .tertiary)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(Card())
    }

    private var donut: some View {
        ZStack {
            if slices.isEmpty {
                Circle().stroke(Color.primary.opacity(0.08), lineWidth: 16)
            } else {
                Chart(slices) { s in
                    SectorMark(angle: .value(showTokens ? "Tokens" : "Coût", s.value), innerRadius: .ratio(0.66), angularInset: 1.6)
                        .cornerRadius(4)
                        .foregroundStyle(s.provider.color)
                }
                .chartLegend(.hidden)
            }
            VStack(spacing: 0) {
                Text(showTokens ? Fmt.tokens(summary.totalTokens) : Fmt.cost(summary.total))
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.6)
                Text(showTokens ? "tokens" : "dollars").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
        }
        .frame(width: 124, height: 124)
        .contentShape(Circle())
        .onTapGesture {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                showTokens.toggle()
            }
        }
        .help("Cliquer pour basculer entre $ et tokens")
        .animation(.easeInOut(duration: 0.35), value: showTokens ? Double(summary.totalTokens) : summary.total)
    }
}

struct PeriodPicker: View {
    @Binding var period: Period
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Period.allCases) { p in
                Text(p.title)
                    .font(.system(size: 11.5, weight: period == p ? .semibold : .regular))
                    .foregroundStyle(period == p ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background {
                        if period == p {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Color(nsColor: .controlBackgroundColor))
                                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "sel", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { period = p } }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.07)))
    }
}

struct Card: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.06)))
    }
}

// MARK: - Carte provider

/// Logo vectoriel authentique Claude (soleil/astérisque à 11 rayons).
struct ClaudeLogoView: View {
    var size: CGFloat = 14
    private static let rays: [(angle: Double, length: CGFloat)] = [
        (0, 0.48), (33, 0.44), (66, 0.48), (98, 0.42), (130, 0.48),
        (164, 0.44), (196, 0.48), (229, 0.43), (262, 0.48), (295, 0.44), (328, 0.46)
    ]

    var body: some View {
        Canvas { ctx, sz in
            let c = CGPoint(x: sz.width / 2, y: sz.height / 2)
            let s = min(sz.width, sz.height)
            let lw = max(1.15, s * 0.115)
            for ray in Self.rays {
                let rad = ray.angle * .pi / 180
                let end = CGPoint(x: c.x + cos(rad) * s * ray.length,
                                  y: c.y + sin(rad) * s * ray.length)
                var p = Path()
                p.move(to: c)
                p.addLine(to: end)
                ctx.stroke(p, with: .foreground, style: StrokeStyle(lineWidth: lw, lineCap: .round))
            }
            let dotR = s * 0.14
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - dotR, y: c.y - dotR, width: dotR * 2, height: dotR * 2)),
                     with: .foreground)
        }
        .frame(width: size, height: size)
    }
}

struct ProviderIcon: View {
    let provider: Provider
    var size: CGFloat = 30

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            .fill(provider.color.opacity(0.16))
            .frame(width: size, height: size)
            .overlay {
                if provider == .claude {
                    ClaudeLogoView(size: size * 0.56)
                        .foregroundStyle(provider.color)
                } else {
                    Image(systemName: provider.symbol)
                        .font(.system(size: size * 0.46, weight: .bold))
                        .foregroundStyle(provider.color)
                }
            }
    }
}

struct LimitBar: View {
    let window: LimitWindow
    let color: Color
    @State private var shown = false

    private func pctText(_ pct: Double) -> String {
        if pct > 0 && pct < 10 && abs(pct - pct.rounded()) >= 0.05 {
            return String(format: "%.1f %%", pct).replacingOccurrences(of: ".", with: ",")
        }
        return "\(Int(pct.rounded())) %"
    }

    var body: some View {
        let now = Date()
        let pct = window.effectivePercent(now: now)
        let pace = window.elapsedPercent(now: now)
        let tint: Color = pct >= 90 ? .red : (pct >= 75 ? .orange : color)
        let fastPace = pace.map { pct > $0 + 18 && pct >= 25 } ?? false

        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Text(window.label).font(.system(size: 11.5, weight: .medium))
                if fastPace {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.orange)
                        .help("Rythme rapide par rapport au temps écoulé dans la fenêtre")
                }
                Spacer()
                if let r = window.resetsAt {
                    Text(r < now ? "réinitialisé" : "reset \(Fmt.countdown(to: r, now: now))")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .help(r < now ? "Fenêtre réinitialisée" : "Reset prévu à \(Fmt.resetClock(r, now: now))")
                }
                Text(pctText(pct))
                    .font(.system(size: 11.5, weight: .bold, design: .rounded)).monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.09))
                    Capsule()
                        .fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(geo.size.width * (shown ? pct / 100 : 0), pct > 0 ? 6 : 0))
                    if let pace, pace > 2 && pace < 98 {
                        Rectangle()
                            .fill(Color.primary.opacity(0.32))
                            .frame(width: 1.5, height: 10)
                            .offset(x: geo.size.width * pace / 100 - 0.75)
                    }
                }
            }
            .frame(height: 7)
        }
        .onAppear { withAnimation(.easeOut(duration: 0.55)) { shown = true } }
    }
}

struct ProviderCard: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var actions: AppActions
    let provider: Provider
    let period: Period
    let isExpanded: Bool
    var openAccounts: () -> Void = {}
    let toggle: () -> Void

    @State private var showMonthlyChart = false

    private var ps: ProviderSummary { store.snapshot.summaries[period]?.providers[provider] ?? ProviderSummary() }
    private var limits: ProviderLimits? { store.limits[provider] }
    private var extraAccounts: [AccountLimitsSnapshot] {
        let all = store.accountLimits[provider] ?? []
        return all
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: toggle) {
                HStack(spacing: 10) {
                    ProviderIcon(provider: provider)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(provider.name).font(.system(.subheadline, weight: .semibold))
                            if let plan = limits?.plan, !plan.isEmpty {
                                Text(plan.capitalized)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                                    .background(Capsule().fill(provider.color.opacity(0.18)))
                                    .foregroundStyle(provider.color)
                            }
                            if extraAccounts.count > 1 {
                                Text("\(extraAccounts.count) comptes")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text("\(Fmt.tokens(ps.totals.all)) tokens")
                            .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer()
                    Text(Fmt.cost(ps.cost))
                        .font(.system(size: 17, weight: .bold, design: .rounded)).monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            limitsSection

            if isExpanded { details.transition(.opacity.combined(with: .move(edge: .top))) }
        }
        .padding(12)
        .background(Card())
    }

    @ViewBuilder private var limitsSection: some View {
        if extraAccounts.count > 1 {
            VStack(spacing: 10) {
                ForEach(extraAccounts) { acc in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Image(systemName: "person.circle").font(.system(size: 9.5)).foregroundStyle(.secondary)
                            Text(acc.label).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
                            if let pl = acc.limits.plan, !pl.isEmpty {
                                Text(pl).font(.system(size: 8.5, weight: .bold)).foregroundStyle(provider.color)
                            }
                            Spacer()
                            if !acc.isLocalAuto || extraAccounts.count > 1 {
                                Button {
                                    if provider == .claude && !acc.isLocalAuto {
                                        actions.removeClaudeAccount(acc.id)
                                    } else {
                                        actions.removeAccountSnapshot(provider, acc.id)
                                    }
                                } label: {
                                    Image(systemName: "xmark").font(.system(size: 8.5)).foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Retirer ce compte")
                            }
                        }
                        ForEach(acc.limits.windows) { w in
                            LimitBar(window: w, color: provider.color)
                        }
                        if let c = acc.limits.credits {
                            creditsRow(c)
                        }
                    }
                }
            }
        } else if let l = limits, !l.windows.isEmpty {
            VStack(spacing: 8) {
                ForEach(l.windows) { w in LimitBar(window: w, color: provider.color) }
                if let c = l.credits {
                    creditsRow(c)
                }
                if Date().timeIntervalSince(l.updated) > 300 {
                    HStack(spacing: 4) {
                        Image(systemName: "clock").font(.system(size: 9))
                        Text("Quotas mis à jour \(Fmt.ago(l.updated))").font(.system(size: 9.5))
                        Spacer()
                    }
                    .foregroundStyle(.tertiary)
                }
            }
        } else {
            HStack(spacing: 5) {
                Image(systemName: "gauge.with.needle").font(.system(size: 10))
                Text(provider == .claude || provider == .openai
                     ? "Limites : connecte un compte ou l'extension"
                     : "Limites non exposées par \(provider.shortName)")
                    .font(.system(size: 10.5))
            }
            .foregroundStyle(.tertiary)
        }
    }

    private func creditsRow(_ c: QuotaCreditInfo) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "sparkles").font(.system(size: 9)).foregroundStyle(provider.color)
            Text(c.label).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
            Spacer()
            Text(c.detail).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.top, 1)
    }

    @ViewBuilder private var calibrationNote: some View {
        let cal = store.calibration[provider]
        let fit = store.webFits[provider]
        let rate = store.rateEstimates[provider]
        let note: String = {
            if let f = fit {
                return String(format: "Calibré : %.1f %%/$, web ×%.2f (%d mes.)", f.percentPerDollar, f.factor, f.points)
            }
            if let r = rate, r.learned {
                return String(format: "Quota calibré : %.1f %%/$ (%d mesures)", r.percentPerDollar, r.points)
            }
            let p = cal.progress
            if provider == .claude && store.extensionLastSeen == nil { return "Calibration : en attente de l'extension" }
            if let r = rate {
                return String(format: "Estimation quota : ~%.1f %%/$ (%d/%d mes.)", r.percentPerDollar, p.points, p.needed)
            }
            return "Calibration : \(p.points)/\(p.needed) mesures"
        }()
        HStack(spacing: 4) {
            Image(systemName: (fit != nil || rate?.learned == true) ? "checkmark.seal" : "scope").font(.system(size: 9))
            Text(note).font(.system(size: 9.5))
            Spacer()
            if fit != nil || cal.progress.points > 0 {
                Button("Réinit.") { store.resetCalibration(for: provider) }.buttonStyle(.plain).font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
        }
        .foregroundStyle(.secondary)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider().opacity(0.5)

            // Répartition hebdomadaire Claude (Code / Chats / Cowork…)
            if let bd = limits?.breakdown, !bd.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Répartition semaine (quota)")
                        .font(.system(size: 9.5, weight: .medium)).foregroundStyle(.tertiary)
                    GeometryReader { geo in
                        let tot = max(bd.reduce(0) { $0 + $1.percent }, 1)
                        HStack(spacing: 2) {
                            ForEach(Array(bd.enumerated()), id: \.element.id) { idx, row in
                                Capsule()
                                    .fill(provider.color.opacity(idx == 0 ? 1.0 : (idx == 1 ? 0.52 : 0.25)))
                                    .frame(width: max(geo.size.width * row.percent / tot, 4))
                            }
                        }
                    }
                    .frame(height: 5)
                    HStack(spacing: 10) {
                        ForEach(bd.prefix(3)) { row in
                            Text("\(row.label) \(Int(row.percent.rounded())) %")
                                .font(.system(size: 9.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }

            // Tokens
            Grid(horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    stat("Entrée", ps.totals.input)
                    stat("Sortie", ps.totals.output)
                }
                GridRow {
                    stat("Cache lu", ps.totals.cacheRead)
                    stat("Cache écrit", ps.totals.cacheWrite)
                }
            }

            // Source breakdown (clear label for Antigravity vs Gemini Web chat)
            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Label(provider == .gemini ? "Antigravity / CLI \(Fmt.cost(ps.cliCost))" : "Local \(Fmt.cost(ps.cliCost))", systemImage: "terminal")
                    Spacer()
                    if ps.webCost > 0 || ps.remoteCost == 0 {
                        Label(provider == .gemini ? "Web chat ~\(Fmt.cost(ps.webCost))" : "Web ~\(Fmt.cost(ps.webCost))", systemImage: "globe")
                    }
                    if ps.remoteCost > 0 {
                        Label("En ligne ~\(Fmt.cost(ps.remoteCost))", systemImage: "cloud")
                            .help("Sessions Claude Code Web / usage distant.")
                    }
                }
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                GeometryReader { geo in
                    let total = max(ps.cliCost + ps.webCost + ps.remoteCost, 0.0001)
                    HStack(spacing: 2) {
                        if ps.cliCost > 0 {
                            Capsule().fill(provider.color).frame(width: max(geo.size.width * ps.cliCost / total, 4))
                        }
                        if ps.webCost > 0 {
                            Capsule().fill(provider.color.opacity(0.45)).frame(width: max(geo.size.width * ps.webCost / total, 4))
                        }
                        if ps.remoteCost > 0 {
                            Capsule().fill(provider.color.opacity(0.22)).frame(width: max(geo.size.width * ps.remoteCost / total, 4))
                        }
                        if ps.cliCost + ps.webCost + ps.remoteCost == 0 {
                            Capsule().fill(Color.primary.opacity(0.08))
                        }
                    }
                }
                .frame(height: 5)
                if provider == .claude || provider == .openai { calibrationNote }
                if provider == .gemini {
                    Text("Gemini web (gemini.google.com) est séparé d'Antigravity et estimé via l'extension Chrome.")
                        .font(.system(size: 9)).foregroundStyle(.tertiary)
                }
            }

            // Modèles
            if !ps.models.isEmpty {
                VStack(spacing: 6) {
                    ForEach(ps.models.prefix(5)) { m in
                        HStack(spacing: 8) {
                            Text(m.model).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(Fmt.tokens(m.totals.all)).font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                            Text(Fmt.cost(m.cost)).font(.system(size: 11, weight: .semibold, design: .rounded))
                                .monospacedDigit().frame(width: 52, alignment: .trailing)
                        }
                    }
                }
            }

            // Graphique adaptatif : Aujourd'hui (24h), Hier (24h), 7 jours, 30 jours, ou Par mois
            let chartData = buildChartData()
            UsageBarChart(
                title: chartData.title,
                buckets: chartData.buckets,
                color: provider.color,
                showMonthly: $showMonthlyChart
            )

            HStack {
                if let last = ps.last {
                    Text("Dernière activité \(Fmt.ago(last))").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Spacer()
                if provider == .claude {
                    Button {
                        openAccounts()
                    } label: {
                        Label("Gérer les comptes", systemImage: "person.badge.plus")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private static let shortDayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "d MMM"
        return f
    }()

    private func buildChartData() -> (title: String, buckets: [ChartBucket]) {
        if showMonthlyChart {
            let months = store.snapshot.monthly[provider] ?? []
            return ("12 derniers mois", months)
        }
        switch period {
        case .today:
            return ("Aujourd'hui (24 h)", store.snapshot.hourlyToday[provider] ?? [])
        case .yesterday:
            return ("Hier (24 h)", store.snapshot.hourlyYesterday[provider] ?? [])
        case .week:
            let days = (store.snapshot.daily[provider] ?? []).suffix(7)
            let buckets = days.enumerated().map { idx, d in
                ChartBucket(id: "w\(idx)", label: Self.shortDayFmt.string(from: d.day), cost: d.cost, tokens: d.tokens)
            }
            return ("7 derniers jours", buckets)
        case .month:
            let days = store.snapshot.daily[provider] ?? []
            let buckets = days.enumerated().map { idx, d in
                ChartBucket(id: "d\(idx)", label: Self.shortDayFmt.string(from: d.day), cost: d.cost, tokens: d.tokens)
            }
            return ("30 derniers jours", buckets)
        }
    }

    private func stat(_ label: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(Fmt.tokens(value)).font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct UsageBarChart: View {
    let title: String
    let buckets: [ChartBucket]
    let color: Color
    @Binding var showMonthly: Bool
    @State private var hoveredIndex: Int?

    var body: some View {
        let maxCost = max(buckets.map(\.cost).max() ?? 0, 0.0001)
        let hasData = buckets.contains { $0.cost > 0 }
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if let i = hoveredIndex, buckets.indices.contains(i) {
                    let b = buckets[i]
                    Text(b.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(Fmt.cost(b.cost))
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(color)
                    Text("· \(Fmt.tokens(b.tokens)) tok.")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text(title)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showMonthly.toggle() }
                    } label: {
                        Text(showMonthly ? "Période" : "Par mois")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(showMonthly ? 0.16 : 0.07)))
                            .foregroundStyle(showMonthly ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(height: 16)

            if !hasData {
                HStack {
                    Spacer()
                    Text("Aucune dépense sur cette période").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(height: 44)
            } else {
                GeometryReader { geo in
                    let count = max(buckets.count, 1)
                    let spacing: CGFloat = count > 20 ? 2 : 3
                    let barW = max((geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count), 3)
                    HStack(alignment: .bottom, spacing: spacing) {
                        ForEach(Array(buckets.enumerated()), id: \.element.id) { idx, b in
                            let ratio = b.cost / maxCost
                            let h = b.cost > 0 ? max(geo.size.height * ratio, 4) : 2
                            let isHovered = hoveredIndex == idx
                            let dim = hoveredIndex != nil && !isHovered
                            RoundedRectangle(cornerRadius: count > 20 ? 1.5 : 2.5, style: .continuous)
                                .fill(b.cost > 0 ? AnyShapeStyle(color.gradient) : AnyShapeStyle(Color.primary.opacity(0.08)))
                                .opacity(dim ? 0.32 : 1.0)
                                .frame(width: barW, height: h)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            let idx = Int(loc.x / (geo.size.width / CGFloat(count)))
                            hoveredIndex = min(max(idx, 0), count - 1)
                        case .ended:
                            hoveredIndex = nil
                        }
                    }
                }
                .frame(height: 46)
            }
        }
    }
}

// MARK: - Carte Capot fermé (ultra-compacte, 1 seule ligne)

struct AwakeCard: View {
    @EnvironmentObject var awake: AwakeManager
    @AppStorage("awake.customMinutes") private var customMinutes = 90
    @State private var showCustomPopover = false

    private let presets: [(String, TimeInterval?)] = [
        ("30m", 1800), ("1h", 3600), ("2h", 7200), ("∞", nil),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if awake.isActive {
                activeRow
            } else {
                compactRow
            }

            if awake.externalLidActive {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.system(size: 10))
                    Text("SleepDisabled 1 actif hors de l'app").font(.system(size: 10))
                    Spacer()
                    Button("Réactiver") { awake.disableExternalLid() }.controlSize(.mini)
                }
                .padding(.top, 2)
            }
            if let err = awake.errorMessage {
                Text(err).font(.system(size: 10)).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Card())
    }

    private var compactRow: some View {
        HStack(spacing: 6) {
            Label("Capot fermé", systemImage: "laptopcomputer")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            if !awake.lidHelperReady {
                Button("Configurer") { awake.installLidHelper() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            } else {
                ForEach(presets, id: \.0) { p in
                    Button { awake.start(duration: p.1) } label: {
                        Text(p.0)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }
                Button { showCustomPopover.toggle() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Durée personnalisée")
                .popover(isPresented: $showCustomPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Durée personnalisée").font(.system(.caption, weight: .semibold))
                        HStack(spacing: 6) {
                            TextField("min", value: $customMinutes, format: .number)
                                .textFieldStyle(.roundedBorder).frame(width: 58)
                            Text("min").font(.caption).foregroundStyle(.secondary)
                            Button("OK") {
                                showCustomPopover = false
                                awake.start(duration: TimeInterval(max(customMinutes, 1) * 60))
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private var activeRow: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                    Image(systemName: "laptopcomputer").font(.system(size: 12, weight: .semibold))
                    if let end = awake.endDate {
                        Text(Fmt.clock(Int(end.timeIntervalSince(ctx.date))))
                            .font(.system(size: 13.5, weight: .bold, design: .rounded)).monospacedDigit()
                    } else {
                        Text("∞").font(.system(size: 15, weight: .bold, design: .rounded))
                    }
                    Spacer()
                    if awake.endDate != nil {
                        Button("+30m") { awake.extend(by: 1800) }
                            .controlSize(.small).buttonStyle(.bordered)
                    }
                    Button("Arrêter", role: .destructive) { awake.stop() }
                        .controlSize(.small).buttonStyle(.borderedProminent).tint(.red)
                }
                if let start = awake.startDate, let end = awake.endDate {
                    let total = max(end.timeIntervalSince(start), 1)
                    ProgressView(value: min(max(ctx.date.timeIntervalSince(start) / total, 0), 1))
                        .tint(.green)
                        .controlSize(.small)
                }
            }
        }
    }
}

// MARK: - Comptes Claude (multi-comptes par cookies)

struct ClaudeCookieSetupCard: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var actions: AppActions
    @Binding var isPresented: Bool
    @State private var labelInput: String = ""
    @State private var cookieInput: String = ""
    @State private var isTesting = false
    @State private var feedback: (text: String, isError: Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ClaudeLogoView(size: 14).foregroundStyle(Provider.claude.color)
                Text("Comptes Claude (cookies)")
                    .font(.system(.caption, weight: .semibold))
                Spacer()
                Button {
                    withAnimation { isPresented = false }
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if !store.claudeAccounts.isEmpty {
                VStack(spacing: 4) {
                    ForEach(store.claudeAccounts) { acc in
                        HStack(spacing: 6) {
                            Image(systemName: "person.circle.fill").font(.system(size: 11)).foregroundStyle(Provider.claude.color)
                            Text(acc.label).font(.caption).lineLimit(1)
                            Spacer()
                            Button("Supprimer", role: .destructive) {
                                actions.removeClaudeAccount(acc.id)
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                    }
                }
                Divider().opacity(0.4)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Ajoute un compte Claude (ex. Perso, Travail) via le Cookie ou sessionKey de claude.ai/settings/usage.")
                Text("Gemini : multi-comptes auto via Antigravity (garde l'historique quand tu changes de compte).")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                TextField("Nom (ex. Perso)", text: $labelInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .frame(width: 110)
                SecureField("Cookie / sessionKey=sk-ant-…", text: $cookieInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                Button("Coller") {
                    if let clip = NSPasteboard.general.string(forType: .string), !clip.isEmpty {
                        cookieInput = clip
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }

            if let fb = feedback {
                HStack(spacing: 6) {
                    Image(systemName: fb.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(fb.isError ? .red : .green)
                    Text(fb.text).font(.caption2).foregroundStyle(fb.isError ? .red : .green)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Button {
                    if let url = URL(string: "https://claude.ai/settings/usage") { NSWorkspace.shared.open(url) }
                } label: {
                    Label("claude.ai", systemImage: "arrow.up.right.square").font(.caption2)
                }
                .controlSize(.small).buttonStyle(.bordered)

                Spacer()

                Button {
                    let lbl = labelInput
                    let raw = cookieInput
                    isTesting = true
                    feedback = nil
                    Task {
                        let res = await actions.saveClaudeAccount(lbl, raw)
                        await MainActor.run {
                            isTesting = false
                            switch res {
                            case .success(let l):
                                let summary = l.windows.prefix(2).map { "\($0.label): \(Int($0.effectivePercent().rounded()))%" }.joined(separator: " · ")
                                feedback = ("Ajouté ! \(summary)", false)
                                labelInput = ""
                                cookieInput = ""
                            case .failure(let err):
                                feedback = (err.localizedDescription, true)
                            }
                        }
                    }
                } label: {
                    if isTesting { ProgressView().controlSize(.small) } else { Text("Ajouter & tester") }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTesting)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Provider.claude.color.opacity(0.35)))
        )
    }
}

// MARK: - Étiquette de la barre de menus (sans tasse)

struct MenuBadge: Identifiable {
    let id: String
    let symbol: String
    let lines: [String]
    var tags: [String] = []
}

struct MenuBarLabel: View {
    let badges: [MenuBadge]
    var cost: String? = nil
    var lidActive: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            ForEach(badges) { b in
                HStack(spacing: 3) {
                    if b.id == Provider.claude.rawValue {
                        ClaudeLogoView(size: 13.5)
                    } else {
                        Image(systemName: b.symbol).font(.system(size: 12, weight: .heavy))
                    }
                    VStack(alignment: .leading, spacing: -1) {
                        ForEach(Array(b.lines.enumerated()), id: \.offset) { i, l in
                            HStack(spacing: 2) {
                                Text(l).font(.system(size: b.lines.count > 1 ? 9.5 : 11, weight: .bold, design: .rounded))
                                if i < b.tags.count {
                                    Text(b.tags[i]).font(.system(size: 6.5, weight: .semibold)).opacity(0.65)
                                }
                            }
                            .lineLimit(1).fixedSize()
                        }
                    }
                }
                .fixedSize()
            }
            if let cost, !cost.isEmpty {
                if !badges.isEmpty {
                    RoundedRectangle(cornerRadius: 1).frame(width: 1.2, height: 13).opacity(0.35)
                        .padding(.horizontal, -2)
                }
                Text(cost).font(.system(size: 13, weight: .heavy, design: .rounded)).lineLimit(1).fixedSize()
            }
            if lidActive {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 11.5, weight: .bold))
            }
        }
        .fixedSize()
        .foregroundStyle(.black)
        .padding(.horizontal, 4)
        .frame(height: 22)
    }
}

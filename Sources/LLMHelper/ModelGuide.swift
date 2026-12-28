import SwiftUI
import Charts

struct ModelProfile: Identifiable, Equatable {
    var id: String { slug }
    let slug: String
    let displayName: String
    let shortLabel: String
    let provider: Provider
    let intelligence: Double     // 0–100 (indice comparatif indicatif, déc. 2026)
    let coding: Double
    let reasoning: Double
    let speed: Double
    let contextLabel: String
    let note: String
    let releaseTag: String
    var labelPos: LabelPos = .top

    enum LabelPos: Equatable { case top, bottom, leading, trailing }

    var liveInputPerM: Double { PricingBook.shared.rates(model: slug, provider: provider).input * 1e6 }
    var liveOutputPerM: Double { PricingBook.shared.rates(model: slug, provider: provider).output * 1e6 }
    var blendedPerM: Double { (liveInputPerM * 3 + liveOutputPerM) / 4 }
    var logCost: Double { log10(max(blendedPerM, 0.08)) }
}

struct TaskRecommendation: Identifiable {
    var id: String { task }
    let task: String
    let icon: String
    let best: String
    let bestProvider: Provider
    let value: String
    let valueProvider: Provider
    let fast: String
    let fastProvider: Provider
    let tip: String
}

enum ModelCatalog {
    /// Catalogue à jour (décembre 2026) adossé aux vrais tarifs API LiteLLM.
    static let profiles: [ModelProfile] = [
        // Claude (Anthropic)
        ModelProfile(slug: "claude-opus-5-6", displayName: "Claude Opus 5.6", shortLabel: "Opus 5.6", provider: .claude,
                     intelligence: 97, coding: 98, reasoning: 96, speed: 56, contextLabel: "1M",
                     note: "Leader code agentique, terminal (Terminal-Bench 4.1) & refactors critiques.",
                     releaseTag: "Flagship", labelPos: .leading),
        ModelProfile(slug: "claude-sonnet-5-6", displayName: "Claude Sonnet 5.6", shortLabel: "Sonnet 5.6", provider: .claude,
                     intelligence: 93, coding: 94, reasoning: 91, speed: 78, contextLabel: "1M",
                     note: "Très proche d'Opus 5.6 à moitié prix : meilleur modèle quotidien pour coder.",
                     releaseTag: "Top valeur", labelPos: .top),
        ModelProfile(slug: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", shortLabel: "Haiku 5.5", provider: .claude,
                     intelligence: 76, coding: 77, reasoning: 73, speed: 97, contextLabel: "1M",
                     note: "Ultra-rapide et économique ($0.10/$0.50) pour sous-agents & triage.",
                     releaseTag: "Rapide", labelPos: .top),

        // Gemini (Google)
        ModelProfile(slug: "gemini-4-carbon", displayName: "Gemini 4 Carbon", shortLabel: "G4 Carbon", provider: .gemini,
                     intelligence: 95, coding: 92, reasoning: 95, speed: 58, contextLabel: "1M+",
                     note: "Poids lourd raisonnement long horizon, architecture et cybersécurité.",
                     releaseTag: "Flagship", labelPos: .bottom),
        ModelProfile(slug: "gemini-4-neon", displayName: "Gemini 4 Neon", shortLabel: "G4 Neon", provider: .gemini,
                     intelligence: 94, coding: 92, reasoning: 94, speed: 74, contextLabel: "1M+",
                     note: "Excellent équilibre reasoning/coût (~32 % moins cher par tâche que Carbon) ; leader automatisation.",
                     releaseTag: "Équilibre", labelPos: .trailing),
        ModelProfile(slug: "gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", shortLabel: "G4 Hydrogen", provider: .gemini,
                     intelligence: 88, coding: 87, reasoning: 86, speed: 86, contextLabel: "1M+",
                     note: "Faible latence et fiable pour code quotidien, scripts et sous-tâches.",
                     releaseTag: "Quotidien", labelPos: .bottom),
        ModelProfile(slug: "gemini-3.8-flash", displayName: "Gemini 3.8 Flash", shortLabel: "G3.8 Flash", provider: .gemini,
                     intelligence: 81, coding: 80, reasoning: 79, speed: 95, contextLabel: "1M",
                     note: "Synthèse web, extraction et gros volume à coût mini.",
                     releaseTag: "Volume", labelPos: .bottom),

        // ChatGPT (OpenAI)
        ModelProfile(slug: "gpt-6.3-astra", displayName: "GPT-6.3 Astra", shortLabel: "Astra 6.3", provider: .openai,
                     intelligence: 97, coding: 95, reasoning: 98, speed: 52, contextLabel: "922k",
                     note: "Leader sciences & raisonnement profond (Terminal-Bench-Science, GPQA).",
                     releaseTag: "Flagship", labelPos: .leading),
        ModelProfile(slug: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", shortLabel: "Sol 6.2", provider: .openai,
                     intelligence: 91, coding: 91, reasoning: 91, speed: 75, contextLabel: "922k",
                     note: "Polyvalent pour dev, rédaction et appels d'outils à prix contenu.",
                     releaseTag: "Polyvalent", labelPos: .bottom),
        ModelProfile(slug: "gpt-6.1-terra", displayName: "GPT-6.1 Terra", shortLabel: "Terra 6.1", provider: .openai,
                     intelligence: 85, coding: 84, reasoning: 84, speed: 88, contextLabel: "922k",
                     note: "Intermédiaire économique pour exécution courante et revue rapide.",
                     releaseTag: "Éco", labelPos: .top),
        ModelProfile(slug: "gpt-6-luna", displayName: "GPT-6 Luna", shortLabel: "Luna 6", provider: .openai,
                     intelligence: 75, coding: 74, reasoning: 72, speed: 98, contextLabel: "922k",
                     note: "Ultra économique ($0.10/$0.50) pour classification, JSON et volume massif.",
                     releaseTag: "Volume", labelPos: .bottom),

        // Mistral
        ModelProfile(slug: "mistral-large-3", displayName: "Mistral Large 3", shortLabel: "Mistral L3", provider: .mistral,
                     intelligence: 84, coding: 83, reasoning: 82, speed: 84, contextLabel: "262k",
                     note: "Imbattable en prix européen ($0.50/$1.50), excellent en français.",
                     releaseTag: "EU / Prix", labelPos: .top),
    ]

    static let tasks: [TaskRecommendation] = [
        TaskRecommendation(task: "Code complexe & Architecture", icon: "cpu",
                           best: "Claude Opus 5.6", bestProvider: .claude,
                           value: "Claude Sonnet 5.6", valueProvider: .claude,
                           fast: "Gemini 4 Hydrogen", fastProvider: .gemini,
                           tip: "Planifie & refactore avec Opus 5.6, implémente le gros des fichiers avec Sonnet 5.6."),
        TaskRecommendation(task: "Exécution rapide & Éditions", icon: "bolt.fill",
                           best: "Claude Sonnet 5.6", bestProvider: .claude,
                           value: "Gemini 4 Hydrogen", valueProvider: .gemini,
                           fast: "Claude Haiku 5.5", fastProvider: .claude,
                           tip: "Éditions simples, renommages et tests : inutile de brûler du quota Opus."),
        TaskRecommendation(task: "Débogage & Revue de code", icon: "ladybug",
                           best: "Claude Opus 5.6", bestProvider: .claude,
                           value: "GPT-6.2 Sol", valueProvider: .openai,
                           fast: "Claude Sonnet 5.6", fastProvider: .claude,
                           tip: "Fais relire le code d'un modèle par un autre éditeur pour repérer les angles morts."),
        TaskRecommendation(task: "Raisonnement profond & Maths", icon: "function",
                           best: "GPT-6.3 Astra", bestProvider: .openai,
                           value: "Gemini 4 Carbon", valueProvider: .gemini,
                           fast: "GPT-6.2 Sol", fastProvider: .openai,
                           tip: "Astra 6.3 domine les problèmes multi-étapes difficiles ; active l'effort élevé au besoin."),
        TaskRecommendation(task: "Recherche scientifique & Papiers", icon: "atom",
                           best: "GPT-6.3 Astra", bestProvider: .openai,
                           value: "Gemini 4 Neon", valueProvider: .gemini,
                           fast: "Gemini 3.8 Flash", fastProvider: .gemini,
                           tip: "Astra 6.3 mène Terminal-Bench-Science ; Gemini excelle pour avaler des PDF longs."),
        TaskRecommendation(task: "Recherche web & Synthèse", icon: "globe",
                           best: "Gemini 4 Neon", bestProvider: .gemini,
                           value: "Gemini 3.8 Flash", valueProvider: .gemini,
                           fast: "GPT-6 Luna", fastProvider: .openai,
                           tip: "Flash ou Luna synthétisent 10+ sources pour une fraction de centime."),
        TaskRecommendation(task: "Automatisation & Workflows", icon: "arrow.triangle.branch",
                           best: "Gemini 4 Neon", bestProvider: .gemini,
                           value: "Claude Sonnet 5.6", valueProvider: .claude,
                           fast: "GPT-6.1 Terra", fastProvider: .openai,
                           tip: "Gemini 4 Neon est référence sur les enchaînements d'outils multi-tours fiables."),
        TaskRecommendation(task: "Brainstorming & Nouvelles idées", icon: "lightbulb.fill",
                           best: "Claude Opus 5.6", bestProvider: .claude,
                           value: "GPT-6.2 Sol", valueProvider: .openai,
                           fast: "Gemini 4 Hydrogen", fastProvider: .gemini,
                           tip: "Demande 3 angles opposés à deux modèles différents pour éviter les réponses formatées."),
        TaskRecommendation(task: "Rédaction & Communication (FR)", icon: "text.alignleft",
                           best: "Claude Sonnet 5.6", bestProvider: .claude,
                           value: "Mistral Large 3", valueProvider: .mistral,
                           fast: "Gemini 3.8 Flash", fastProvider: .gemini,
                           tip: "Sonnet 5.6 et Mistral Large 3 ($0.50/$1.50) ont le style français le plus naturel."),
        TaskRecommendation(task: "Grand contexte (repos, PDFs)", icon: "doc.text.magnifyingglass",
                           best: "Gemini 4 Carbon", bestProvider: .gemini,
                           value: "Gemini 4 Neon", valueProvider: .gemini,
                           fast: "Gemini 4 Hydrogen", fastProvider: .gemini,
                           tip: "Gemini 4 encaisse 1M+ tokens et du multimodal lourd sans explosion tarifaire."),
        TaskRecommendation(task: "Multimodal / Vision & UI", icon: "photo",
                           best: "Claude Opus 5.6", bestProvider: .claude,
                           value: "Gemini 4 Neon", valueProvider: .gemini,
                           fast: "Gemini 3.8 Flash", fastProvider: .gemini,
                           tip: "Opus/Sonnet excellent en design → code UI ; Gemini brille sur vidéo, audio et captures."),
        TaskRecommendation(task: "Agents background & JSON massif", icon: "gearshape.2.fill",
                           best: "Gemini 4 Hydrogen", bestProvider: .gemini,
                           value: "Claude Haiku 5.5", valueProvider: .claude,
                           fast: "GPT-6 Luna", fastProvider: .openai,
                           tip: "Passer d'un flagship à Haiku 5.5 / Luna 6 divise la facture de volume par 30×."),
    ]
}

// MARK: - Fenêtre dédiée (ouverte via le logo Benchmarks à côté des news)

struct BenchmarksWindowView: View {
    @EnvironmentObject var store: UsageStore

    var body: some View {
        ScrollView {
            BenchmarksGuideView(compact: false)
                .padding(22)
        }
        .frame(minWidth: 780, idealWidth: 920, minHeight: 580, idealHeight: 720)
    }
}

struct BenchmarksGuideView: View {
    var compact: Bool = true
    @State private var metric: MetricKind = .intelligence
    @State private var viewMode: ViewMode = .chart
    @State private var filterProvider: Provider? = nil
    @State private var activeModel: ModelProfile? = ModelCatalog.profiles.first

    enum MetricKind: String, CaseIterable, Identifiable {
        case intelligence = "Intelligence"
        case coding = "Code"
        case reasoning = "Raisonnement"
        case speed = "Vitesse"
        var id: String { rawValue }
    }

    enum ViewMode: String, CaseIterable, Identifiable {
        case chart = "Graphique & Tâches"
        case table = "Tableau détaillé"
        var id: String { rawValue }
    }

    private var visibleModels: [ModelProfile] {
        guard let fp = filterProvider else { return ModelCatalog.profiles }
        return ModelCatalog.profiles.filter { $0.provider == fp }
    }

    private func score(_ m: ModelProfile) -> Double {
        switch metric {
        case .intelligence: return m.intelligence
        case .coding: return m.coding
        case .reasoning: return m.reasoning
        case .speed: return m.speed
        }
    }

    private static let costTicks: [(Double, String)] = [
        (log10(0.15), "$0.15"),
        (log10(0.5), "$0.50"),
        (log10(1.0), "$1"),
        (log10(2.0), "$2"),
        (log10(4.0), "$4"),
        (log10(8.0), "$8"),
        (log10(16.0), "$16"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // En-tête
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Benchmarks & Guide des modèles (déc. 2026)").font(.title2.bold())
                    Text("Opus 5.6, Sonnet 5.6, GPT-6.3 Astra, Gemini 4 Carbon/Neon/Hydrogen & Mistral Large 3 — tarifs API live (LiteLLM).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $viewMode) {
                    ForEach(ViewMode.allCases) { v in Text(v.rawValue).tag(v) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }

            if viewMode == .chart {
                chartSection
                tasksSection
            } else {
                tableSection
                tasksSection
            }

            Text("Indices comparatifs indicatifs (0–100) reflétant les classements fin décembre 2026 (Artificial Analysis / Terminal-Bench 4.1) combinés avec les vrais tarifs API issus de LiteLLM. Échelle horizontale logarithmique pour distinguer les modèles économiques.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private var chartSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                // Contrôles : métrique + filtres éditeur
                HStack(spacing: 10) {
                    Picker("Axe Y", selection: $metric) {
                        ForEach(MetricKind.allCases) { k in Text(k.rawValue).tag(k) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 320)

                    Spacer()

                    HStack(spacing: 5) {
                        providerPill(nil, "Tous")
                        ForEach([Provider.claude, .gemini, .openai, .mistral]) { p in
                            providerPill(p, p.shortName)
                        }
                    }
                }

                // Graphique logarithmique spacieux + hover interactif
                Chart(visibleModels) { m in
                    let isSelected = activeModel?.id == m.id
                    PointMark(
                        x: .value("LogCoût", m.logCost),
                        y: .value(metric.rawValue, score(m))
                    )
                    .foregroundStyle(m.provider.color)
                    .symbolSize(isSelected ? 190 : 95)
                    .opacity(activeModel == nil || isSelected ? 1.0 : 0.72)
                    .annotation(position: chartPosition(m.labelPos), spacing: 5) {
                        Text(m.shortLabel)
                            .font(.system(size: isSelected ? 11 : 10, weight: isSelected ? .bold : .medium))
                            .foregroundStyle(isSelected ? m.provider.color : .primary.opacity(0.85))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(isSelected ? m.provider.color.opacity(0.14) : Color.clear))
                    }
                }
                .chartXScale(domain: log10(0.11)...log10(24))
                .chartYScale(domain: metric == .speed ? 45...103 : 68...102)
                .chartXAxis {
                    AxisMarks(values: Self.costTicks.map(\.0)) { val in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3])).foregroundStyle(Color.primary.opacity(0.12))
                        AxisValueLabel {
                            if let v = val.as(Double.self),
                               let tick = Self.costTicks.min(by: { abs($0.0 - v) < abs($1.0 - v) }) {
                                Text(tick.1).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.1))
                        AxisValueLabel().font(.system(size: 10))
                    }
                }
                .chartXAxisLabel("Prix mixte USD / M tokens (échelle log — plus à gauche = moins cher)", alignment: .center)
                .chartYAxisLabel("Indice \(metric.rawValue) (0–100)")
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let loc):
                                    guard let plotFrame = proxy.plotFrame else { return }
                                    let origin = geo[plotFrame].origin
                                    let x = loc.x - origin.x
                                    let y = loc.y - origin.y
                                    var best: (ModelProfile, CGFloat)?
                                    for m in visibleModels {
                                        guard let mx = proxy.position(forX: m.logCost),
                                              let my = proxy.position(forY: score(m)) else { continue }
                                        let dist = hypot(mx - x, my - y)
                                        if dist < 44, (best == nil || dist < best!.1) {
                                            best = (m, dist)
                                        }
                                    }
                                    if let found = best?.0 { activeModel = found }
                                case .ended:
                                    break
                                }
                            }
                    }
                }
                .frame(height: compact ? 250 : 320)

                // Fiche d'inspection au survol / clic
                if let m = activeModel {
                    inspectorCard(m)
                }
            }
            .padding(10)
        }
    }

    private func chartPosition(_ p: ModelProfile.LabelPos) -> AnnotationPosition {
        switch p {
        case .top: return .top
        case .bottom: return .bottom
        case .leading: return .leading
        case .trailing: return .trailing
        }
    }

    private func providerPill(_ p: Provider?, _ title: String) -> some View {
        let on = filterProvider == p
        let col = p?.color ?? Color.accentColor
        return Button {
            filterProvider = p
            if let fp = p, activeModel?.provider != fp {
                activeModel = ModelCatalog.profiles.first { $0.provider == fp }
            }
        } label: {
            HStack(spacing: 4) {
                if let p { Circle().fill(p.color).frame(width: 6, height: 6) }
                Text(title).font(.system(size: 11, weight: on ? .semibold : .regular))
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(on ? col.opacity(0.2) : Color.primary.opacity(0.06)))
            .foregroundStyle(on ? .primary : .secondary)
        }
        .buttonStyle(.plain)
    }

    private func inspectorCard(_ m: ModelProfile) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Circle().fill(m.provider.color).frame(width: 9, height: 9)
                    Text(m.displayName).font(.system(size: 14, weight: .bold))
                    Text(m.releaseTag)
                        .font(.system(size: 9.5, weight: .bold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(m.provider.color.opacity(0.16)))
                        .foregroundStyle(m.provider.color)
                    Text("· ctx \(m.contextLabel)").font(.caption).foregroundStyle(.secondary)
                }
                Text(m.note).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 14) {
                    priceChip("Entrée", m.liveInputPerM)
                    priceChip("Sortie", m.liveOutputPerM)
                    priceChip("Mixte", m.blendedPerM, highlight: true)
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 5) {
                miniBar("Intelligence", m.intelligence, m.provider.color)
                miniBar("Code", m.coding, m.provider.color)
                miniBar("Raisonnement", m.reasoning, m.provider.color)
                miniBar("Vitesse", m.speed, m.provider.color)
            }
            .frame(width: 210)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(m.provider.color.opacity(0.07))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(m.provider.color.opacity(0.22)))
        )
    }

    private func priceChip(_ label: String, _ usdPerM: Double, highlight: Bool = false) -> some View {
        HStack(spacing: 3) {
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(usdPerM < 1 ? String(format: "$%.2f/M", usdPerM) : String(format: "$%.2f/M", usdPerM))
                .font(.system(size: 11, weight: highlight ? .bold : .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(highlight ? .primary : .secondary)
        }
    }

    private func miniBar(_ label: String, _ val: Double, _ color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(color.gradient).frame(width: max(geo.size.width * val / 100, 4))
                }
            }
            .frame(height: 6)
            Text("\(Int(val))").font(.system(size: 10.5, weight: .bold, design: .rounded)).monospacedDigit().frame(width: 24, alignment: .trailing)
        }
    }

    private var tableSection: some View {
        GroupBox("Tous les modèles récents — tarifs API live & indices") {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Modèle").frame(maxWidth: .infinity, alignment: .leading)
                    Text("In / Out ($/M)").frame(width: 102, alignment: .trailing)
                    Text("Ctx").frame(width: 48, alignment: .trailing)
                    Text("Intel.").frame(width: 46, alignment: .trailing)
                    Text("Code").frame(width: 46, alignment: .trailing)
                    Text("Rais.").frame(width: 46, alignment: .trailing)
                    Text("Vit.").frame(width: 46, alignment: .trailing)
                }
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                Divider()
                ForEach(visibleModels.sorted { score($0) > score($1) }) { m in
                    HStack(spacing: 8) {
                        HStack(spacing: 7) {
                            Circle().fill(m.provider.color).frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(m.displayName).font(.system(size: 12, weight: .semibold))
                                Text(m.note).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(String(format: "$%.2f / $%.2f", m.liveInputPerM, m.liveOutputPerM))
                            .font(.system(size: 11, design: .rounded)).monospacedDigit().frame(width: 102, alignment: .trailing)
                        Text(m.contextLabel).font(.system(size: 10.5)).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
                        scoreCell(m.intelligence, m.provider.color)
                        scoreCell(m.coding, m.provider.color)
                        scoreCell(m.reasoning, m.provider.color)
                        scoreCell(m.speed, m.provider.color)
                    }
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        activeModel = m
                        viewMode = .chart
                    }
                    Divider().opacity(0.45)
                }
            }
            .padding(.horizontal, 8)
        }
    }

    private func scoreCell(_ v: Double, _ color: Color) -> some View {
        Text("\(Int(v))")
            .font(.system(size: 11.5, weight: v >= 94 ? .bold : .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(v >= 94 ? color : .primary)
            .frame(width: 46, alignment: .trailing)
    }

    private var tasksSection: some View {
        GroupBox("Quel modèle utiliser selon la tâche ? (12 usages)") {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Tâche & conseil").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Top qualité").frame(width: 138, alignment: .leading)
                    Text("Qualité / prix").frame(width: 138, alignment: .leading)
                    Text("Ultra-rapide").frame(width: 130, alignment: .leading)
                }
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                Divider()
                ForEach(ModelCatalog.tasks) { t in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(t.task, systemImage: t.icon)
                                .font(.system(size: 12, weight: .semibold))
                            Text(t.tip)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        modelBadge(t.best, t.bestProvider, bold: true).frame(width: 138, alignment: .leading)
                        modelBadge(t.value, t.valueProvider, green: true).frame(width: 138, alignment: .leading)
                        modelBadge(t.fast, t.fastProvider).frame(width: 130, alignment: .leading)
                    }
                    .padding(.vertical, 8)
                    Divider().opacity(0.45)
                }
            }
            .padding(.horizontal, 8)
        }
    }

    private func modelBadge(_ name: String, _ provider: Provider, bold: Bool = false, green: Bool = false) -> some View {
        HStack(spacing: 5) {
            Circle().fill(provider.color).frame(width: 6, height: 6)
            Text(name)
                .font(.system(size: 11, weight: bold ? .semibold : .medium))
                .foregroundStyle(green ? .green : .primary)
                .lineLimit(1)
        }
    }
}

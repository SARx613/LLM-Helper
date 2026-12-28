import SwiftUI
import Charts

struct ModelProfile: Identifiable {
    var id: String { slug }
    let slug: String
    let displayName: String
    let provider: Provider
    let intelligence: Double     // 0–100 (indice synthétique indicatif)
    let coding: Double
    let reasoning: Double
    let speed: Double
    let contextLabel: String
    let note: String

    var liveInputPerM: Double { PricingBook.shared.rates(model: slug, provider: provider).input * 1e6 }
    var liveOutputPerM: Double { PricingBook.shared.rates(model: slug, provider: provider).output * 1e6 }
    var blendedPerM: Double { (liveInputPerM * 3 + liveOutputPerM) / 4 }
}

struct TaskRecommendation: Identifiable {
    var id: String { task }
    let task: String
    let icon: String
    let best: String
    let value: String
    let fast: String
    let tip: String
}

enum ModelCatalog {
    static let profiles: [ModelProfile] = [
        ModelProfile(slug: "claude-opus-5-5", displayName: "Claude Opus 5.5", provider: .claude,
                     intelligence: 96, coding: 97, reasoning: 95, speed: 58, contextLabel: "1M",
                     note: "Référence en agentique code, debugging et refactorings complexes."),
        ModelProfile(slug: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", provider: .claude,
                     intelligence: 91, coding: 93, reasoning: 89, speed: 78, contextLabel: "1M",
                     note: "Le meilleur équilibre quotidien pour coder rapidement à moitié prix."),
        ModelProfile(slug: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", provider: .claude,
                     intelligence: 75, coding: 76, reasoning: 72, speed: 97, contextLabel: "200k",
                     note: "Ultra-rapide et quasi gratuit pour sous-agents et triage."),
        ModelProfile(slug: "gemini-4-neon", displayName: "Gemini 4 Neon", provider: .gemini,
                     intelligence: 93, coding: 91, reasoning: 94, speed: 72, contextLabel: "1M+",
                     note: "Excellent en analyse profonde, multimodal et grand contexte."),
        ModelProfile(slug: "gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", provider: .gemini,
                     intelligence: 88, coding: 87, reasoning: 88, speed: 84, contextLabel: "1M+",
                     note: "Très bon rapport qualité/prix sur gros dépôts et docs."),
        ModelProfile(slug: "gemini-3.8-flash", displayName: "Gemini 3.8 Flash", provider: .gemini,
                     intelligence: 80, coding: 79, reasoning: 78, speed: 95, contextLabel: "1M",
                     note: "Très rapide pour synthèse web, extraction et tâches en volume."),
        ModelProfile(slug: "gpt-6.2-astra", displayName: "GPT-6.2 Astra", provider: .openai,
                     intelligence: 95, coding: 93, reasoning: 96, speed: 56, contextLabel: "400k",
                     note: "Modèle frontier OpenAI pour raisonnement exigeant et recherche."),
        ModelProfile(slug: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", provider: .openai,
                     intelligence: 90, coding: 90, reasoning: 90, speed: 76, contextLabel: "400k",
                     note: "Solide et polyvalent pour dev, rédaction et appels d'outils."),
        ModelProfile(slug: "gpt-6-luna", displayName: "GPT-6 Luna", provider: .openai,
                     intelligence: 74, coding: 73, reasoning: 70, speed: 98, contextLabel: "256k",
                     note: "Ultra économique pour classification, JSON et tâches répétitives."),
        ModelProfile(slug: "mistral-large-latest", displayName: "Mistral Large", provider: .mistral,
                     intelligence: 86, coding: 85, reasoning: 84, speed: 80, contextLabel: "128k",
                     note: "Solide alternative européenne pour rédaction FR et code."),
    ]

    static let tasks: [TaskRecommendation] = [
        TaskRecommendation(task: "Code complexe & Architecture", icon: "cpu",
                           best: "Claude Opus 5.5", value: "Claude Sonnet 5.5", fast: "Gemini 4 Hydrogen",
                           tip: "Garde Opus pour les plans/refactors critiques ; bascule sur Sonnet pour implémenter."),
        TaskRecommendation(task: "Exécution rapide & Éditions", icon: "bolt.fill",
                           best: "Claude Sonnet 5.5", value: "Gemini 4 Hydrogen", fast: "Claude Haiku 5.5",
                           tip: "Sonnet ou Hydrogen suffisent largement pour éditer des fichiers et lancer des tests."),
        TaskRecommendation(task: "Débogage & Revue de code", icon: "ladybug",
                           best: "Claude Opus 5.5", value: "GPT-6.2 Sol", fast: "Claude Sonnet 5.5",
                           tip: "Un modèle différent de celui qui a écrit le code repère souvent des bugs subtils."),
        TaskRecommendation(task: "Raisonnement profond & Maths", icon: "function",
                           best: "GPT-6.2 Astra", value: "Gemini 4 Neon", fast: "GPT-6.2 Sol",
                           tip: "Active un mode effort élevé uniquement sur les problèmes vraiment difficiles."),
        TaskRecommendation(task: "Recherche scientifique & Papiers", icon: "atom",
                           best: "GPT-6.2 Astra", value: "Gemini 4 Neon", fast: "Gemini 3.8 Flash",
                           tip: "Gemini gère très bien les PDF longs avec tableaux et figures."),
        TaskRecommendation(task: "Recherche web & Synthèse", icon: "globe",
                           best: "Gemini 4 Neon", value: "Gemini 3.8 Flash", fast: "GPT-6 Luna",
                           tip: "Les modèles Flash/Hydrogen synthétisent 10+ sources à coût minime."),
        TaskRecommendation(task: "Brainstorming & Nouvelles idées", icon: "lightbulb.fill",
                           best: "Claude Opus 5.5", value: "GPT-6.2 Sol", fast: "Gemini 4 Hydrogen",
                           tip: "Demande 3 angles opposés à deux modèles différents pour diversifier."),
        TaskRecommendation(task: "Rédaction & Communication (FR)", icon: "text.alignleft",
                           best: "Claude Sonnet 5.5", value: "Mistral Large", fast: "Gemini 3.8 Flash",
                           tip: "Claude Sonnet et Mistral ont un style français particulièrement naturel."),
        TaskRecommendation(task: "Grand contexte (repos, PDFs)", icon: "doc.text.magnifyingglass",
                           best: "Gemini 4 Neon", value: "Gemini 4 Hydrogen", fast: "Gemini 3.8 Flash",
                           tip: "Privilégie Gemini pour ingérer de gros ensembles de fichiers ou vidéos."),
        TaskRecommendation(task: "Multimodal / Vision & UI", icon: "photo",
                           best: "Gemini 4 Neon", value: "Claude Sonnet 5.5", fast: "Gemini 3.8 Flash",
                           tip: "Sonnet excelle en traduction maquette → code UI ; Gemini brille en vidéo/images."),
        TaskRecommendation(task: "Extraction & JSON structuré", icon: "curlybraces",
                           best: "GPT-6.2 Sol", value: "Gemini 3.8 Flash", fast: "GPT-6 Luna",
                           tip: "Inutile de payer un modèle frontier pour extraire des champs JSON."),
        TaskRecommendation(task: "Agents background & Volume", icon: "gearshape.2.fill",
                           best: "Gemini 4 Hydrogen", value: "Claude Haiku 5.5", fast: "GPT-6 Luna",
                           tip: "Réduire de Opus à Haiku/Luna divise le coût des boucles par 20× à 40×."),
    ]
}

struct BenchmarksGuideView: View {
    @State private var metric: MetricKind = .intelligence

    enum MetricKind: String, CaseIterable, Identifiable {
        case intelligence = "Intelligence"
        case coding = "Code"
        case reasoning = "Raisonnement"
        case speed = "Vitesse"
        var id: String { rawValue }
    }

    private func score(_ m: ModelProfile) -> Double {
        switch metric {
        case .intelligence: return m.intelligence
        case .coding: return m.coding
        case .reasoning: return m.reasoning
        case .speed: return m.speed
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Quel modèle utiliser selon la tâche ?").font(.title3.bold())
                Text("Compare qualité, vitesse et tarifs API live (LiteLLM) pour 12 cas d'usage.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            // Graphique Coût vs Performance
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Coût ($/M tokens) vs \(metric.rawValue)").font(.subheadline.weight(.semibold))
                        Spacer()
                        Picker("", selection: $metric) {
                            ForEach(MetricKind.allCases) { k in Text(k.rawValue).tag(k) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 280)
                    }

                    Chart(ModelCatalog.profiles) { m in
                        PointMark(
                            x: .value("Coût ($/M)", max(m.blendedPerM, 0.08)),
                            y: .value(metric.rawValue, score(m))
                        )
                        .foregroundStyle(m.provider.color)
                        .symbolSize(75)
                        .annotation(position: .top, spacing: 2) {
                            Text(m.displayName.replacingOccurrences(of: "Claude ", with: "").replacingOccurrences(of: "Gemini ", with: "G"))
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .chartXScale(domain: 0...22)
                    .chartYScale(domain: 50...100)
                    .chartXAxisLabel("Prix mixte (USD / M tokens, plus à gauche = moins cher)")
                    .chartYAxisLabel("Indice (0–100)")
                    .frame(height: 185)
                }
                .padding(6)
            }

            // Matrice par tâche (12 cas d'usage)
            GroupBox("Recommandations par tâche (12 usages)") {
                VStack(spacing: 0) {
                    HStack {
                        Text("Tâche").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Top qualité").frame(width: 118, alignment: .leading)
                        Text("Qualité / prix").frame(width: 118, alignment: .leading)
                        Text("Ultra-rapide").frame(width: 118, alignment: .leading)
                    }
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
                    Divider()
                    ForEach(ModelCatalog.tasks) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Label(t.task, systemImage: t.icon)
                                    .font(.system(size: 11, weight: .semibold))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .lineLimit(1)
                                Text(t.best).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.primary).frame(width: 118, alignment: .leading).lineLimit(1)
                                Text(t.value).font(.system(size: 10.5)).foregroundStyle(.green).frame(width: 118, alignment: .leading).lineLimit(1)
                                Text(t.fast).font(.system(size: 10.5)).foregroundStyle(.secondary).frame(width: 118, alignment: .leading).lineLimit(1)
                            }
                            .padding(.vertical, 6)
                            .help(t.tip)
                        }
                        Divider().opacity(0.45)
                    }
                }
                .padding(.horizontal, 6)
            }

            Text("Indices synthétiques indicatifs (0–100) combinés avec les vrais tarifs API issus de LiteLLM. Survole une tâche pour lire l'astuce.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }
}

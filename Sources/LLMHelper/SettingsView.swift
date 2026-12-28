import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var actions: AppActions
    @EnvironmentObject var updater: AppUpdater

    @State private var selectedTab: SettingsTab = .accounts

    enum SettingsTab: String, CaseIterable, Identifiable {
        case accounts = "Comptes"
        case menuBar = "Barre de menus"
        case alerts = "Alertes & Budget"
        case benchmarks = "Benchmarks"
        case tools = "Comparateur"
        case system = "Système"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .accounts: return "person.2.fill"
            case .menuBar: return "menubar.rectangle"
            case .alerts: return "bell.badge.fill"
            case .benchmarks: return "chart.xyaxis.line"
            case .tools: return "arrow.left.arrow.right.circle.fill"
            case .system: return "gearshape.fill"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $selectedTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon).tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 175, max: 190)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch selectedTab {
                    case .accounts: AccountsSettingsTab()
                    case .menuBar: MenuBarSettingsTab()
                    case .alerts: AlertsSettingsTab()
                    case .benchmarks: BenchmarksGuideView()
                    case .tools: ComparatorSettingsTab()
                    case .system: SystemSettingsTab()
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 820, height: 640)
    }
}

// MARK: - Onglet Comptes (multi-comptes universel + import cookies navigateur)

private struct AccountsSettingsTab: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var actions: AppActions

    @State private var provider: Provider = .claude
    @State private var authKind: AccountAuthKind = .cookie
    @State private var label: String = ""
    @State private var secret: String = ""
    @State private var isTesting = false
    @State private var isImporting = false
    @State private var feedback: (String, Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Comptes & multi-providers").font(.title3.bold())
                    Text("Ajoute plusieurs comptes Claude, Gemini, ChatGPT/Codex, Mistral ou OpenRouter.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    isImporting = true
                    feedback = nil
                    Task {
                        let count = await actions.importBrowserCookies()
                        await MainActor.run {
                            isImporting = false
                            feedback = count > 0
                                ? ("\(count) cookie(s) importé(s) et vérifié(s) !", false)
                                : ("Aucun nouveau cookie Claude/ChatGPT détecté dans Firefox, Chrome, Brave ou Arc.", true)
                        }
                    }
                } label: {
                    if isImporting { ProgressView().controlSize(.small) }
                    else { Label("Détecter depuis navigateur", systemImage: "wand.and.stars") }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(isImporting)
            }

            // Comptes détectés automatiquement (OAuth Claude Code, Antigravity)
            let autos = store.allAccountSnapshots().filter { $0.isLocalAuto }
            if !autos.isEmpty {
                GroupBox("Détectés automatiquement en local") {
                    VStack(spacing: 8) {
                        ForEach(autos) { acc in
                            HStack(spacing: 10) {
                                ProviderIcon(provider: acc.provider ?? .claude, size: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(settings.maskLabel(acc.label)).font(.subheadline.weight(.medium))
                                    Text("\((acc.provider ?? .claude).name) · \(acc.limits.source) · \(acc.limits.plan ?? "standard")")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let u = acc.limits.updated as Date? {
                                    Text(Fmt.ago(u)).font(.caption2).foregroundStyle(.tertiary)
                                }
                                Button("Retirer", role: .destructive) {
                                    if let p = acc.provider { actions.removeAccountSnapshot(p, acc.id) }
                                }
                                .controlSize(.mini).buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(6)
                }
            }

            // Comptes ajoutés manuellement
            GroupBox("Comptes ajoutés manuellement (\(store.savedAccounts.count))") {
                if store.savedAccounts.isEmpty {
                    Text("Aucun compte manuel. Ajoute un compte ci-dessous ou clique sur « Détecter depuis navigateur ».")
                        .font(.caption).foregroundStyle(.secondary).padding(6)
                } else {
                    VStack(spacing: 8) {
                        ForEach(store.savedAccounts) { acc in
                            HStack(spacing: 10) {
                                ProviderIcon(provider: acc.provider, size: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(settings.maskLabel(acc.label)).font(.subheadline.weight(.medium))
                                    Text("\(acc.provider.name) · \(acc.authKind.title)")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Supprimer", role: .destructive) {
                                    actions.removeSavedAccount(acc.id)
                                }
                                .controlSize(.small).buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(6)
                }
            }

            // Formulaire d'ajout
            GroupBox("Ajouter un compte") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Picker("Service", selection: $provider) {
                            ForEach(Provider.allCases) { p in Text(p.name).tag(p) }
                        }
                        .frame(width: 210)
                        .onChange(of: provider) { _, p in
                            if p == .openrouter || p == .mistral || p == .gemini { authKind = .apiKey }
                            else { authKind = .cookie }
                        }

                        Picker("Type", selection: $authKind) {
                            if provider == .claude || provider == .openai {
                                Text("Cookie session").tag(AccountAuthKind.cookie)
                            }
                            Text("Clé API").tag(AccountAuthKind.apiKey)
                        }
                        .frame(width: 190)
                    }

                    HStack(spacing: 8) {
                        TextField("Nom (ex. Perso, Travail)", text: $label)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                        SecureField(authKind == .cookie ? "Cookie / sessionKey…" : "Clé API (sk-…)", text: $secret)
                            .textFieldStyle(.roundedBorder)
                        Button("Coller") {
                            if let c = NSPasteboard.general.string(forType: .string), !c.isEmpty { secret = c }
                        }
                        .buttonStyle(.bordered)
                    }

                    if let fb = feedback {
                        HStack(spacing: 6) {
                            Image(systemName: fb.1 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(fb.1 ? .orange : .green)
                            Text(fb.0).font(.caption).foregroundStyle(fb.1 ? .orange : .green)
                        }
                    }

                    HStack {
                        Text("Stocké uniquement en local (~/.config / Application Support, droits 0600).")
                            .font(.caption2).foregroundStyle(.tertiary)
                        Spacer()
                        Button {
                            let p = provider, k = authKind, l = label, s = secret
                            isTesting = true
                            feedback = nil
                            Task {
                                let res = await actions.saveAccount(p, l, k, s)
                                await MainActor.run {
                                    isTesting = false
                                    switch res {
                                    case .success(let lim):
                                        let info = lim.credits?.detail ?? lim.windows.prefix(2).map { "\($0.label): \(Int($0.effectivePercent().rounded()))%" }.joined(separator: " · ")
                                        feedback = ("Connecté ! \(info)", false)
                                        label = ""; secret = ""
                                    case .failure(let err):
                                        feedback = (err.localizedDescription, true)
                                    }
                                }
                            }
                        } label: {
                            if isTesting { ProgressView().controlSize(.small) } else { Text("Ajouter & tester") }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTesting)
                    }
                }
                .padding(8)
            }
        }
    }
}

// MARK: - Onglet Barre de menus

private struct MenuBarSettingsTab: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Barre de menus").font(.title3.bold())
                Text("Contrôle combien de comptes apparaissent en haut et comment les afficher.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            GroupBox("Nombre de comptes affichés") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Text("Comptes max")
                            .font(.subheadline)
                            .frame(width: 100, alignment: .leading)
                        Picker("Comptes max", selection: $settings.menuBarMaxAccounts) {
                            Text("Auto").tag(0)
                            Text("1").tag(1)
                            Text("2").tag(2)
                            Text("3").tag(3)
                            Text("4").tag(4)
                            Text("Tous").tag(99)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 320)
                        Spacer(minLength: 0)
                    }

                    Text("Mode Auto : affiche jusqu'à 2 comptes les plus actifs.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 112)

                    HStack(spacing: 12) {
                        Text("Priorité")
                            .font(.subheadline)
                            .frame(width: 100, alignment: .leading)
                        Picker("Priorité", selection: $settings.menuBarSelectionMode) {
                            ForEach(MenuBarSelectionMode.allCases) { m in Text(m.title).tag(m) }
                        }
                        .labelsHidden()
                        .frame(width: 240, alignment: .leading)
                        Spacer(minLength: 0)
                    }

                    Divider().opacity(0.5)

                    Toggle("Afficher le % restant (façon batterie) au lieu du % utilisé", isOn: $settings.showRemainingPercent)
                    Toggle("Mode confidentialité (flouter les emails, noms et montants $)", isOn: $settings.privacyMode)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if settings.menuBarSelectionMode == .pinned {
                GroupBox("Comptes épinglés") {
                    let all = store.allAccountSnapshots()
                    if all.isEmpty {
                        Text("Aucun compte détecté pour l'instant.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(all) { acc in
                                Toggle(isOn: Binding(
                                    get: { settings.isPinned(acc.id) },
                                    set: { _ in settings.togglePinned(acc.id) }
                                )) {
                                    HStack(spacing: 8) {
                                        ProviderIcon(provider: acc.provider ?? .claude, size: 20)
                                        Text(settings.maskLabel(acc.label)).font(.subheadline)
                                        Text("(\((acc.provider ?? .claude).shortName))").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            GroupBox("Widget bureau") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Afficher le mini widget flottant sur le bureau", isOn: $settings.showDesktopWidget)
                    Text("Déplaçable librement et toujours à portée de main (double-clic pour ouvrir LLM Helper).")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Onglet Alertes & Budget

private struct AlertsSettingsTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var store: UsageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Alertes, budget & abonnements").font(.title3.bold())

            GroupBox("Notifications macOS") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Seuil d'avertissement (80 % utilisé)", isOn: $settings.alertAt80)
                    Toggle("Seuil critique (95 % utilisé)", isOn: $settings.alertAt95)
                    Toggle("Quota réinitialisé (prêt à relancer)", isOn: $settings.alertOnReset)
                    Toggle("Reset imminent non utilisé (< 18 h, > 50 % restants)", isOn: $settings.alertOnUnusedReset)
                    Toggle("Panne / incident API détecté (status pages)", isOn: $settings.alertOnOutage)
                    Toggle("Nouveau modèle ou baisse de prix (LiteLLM)", isOn: $settings.alertOnNewModel)
                }
                .padding(8)
            }

            GroupBox("Budget mensuel ($ équivalent API)") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Objectif mensuel :")
                        TextField("0 = désactivé", value: $settings.monthlyBudgetUSD, format: .number)
                            .textFieldStyle(.roundedBorder).frame(width: 90)
                        Text("USD / mois").foregroundStyle(.secondary)
                    }
                    let spent = store.snapshot.thisMonthCost
                    Text("Dépensé ce mois-ci : \(settings.maskCost(Fmt.cost(spent)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }

            GroupBox("Prix mensuels des abonnements (calcul de rentabilité)") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Claude :").frame(width: 80, alignment: .leading)
                        TextField("20", value: $settings.claudePlanPrice, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                        Text("$/mois").foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Gemini :").frame(width: 80, alignment: .leading)
                        TextField("20", value: $settings.geminiPlanPrice, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                        Text("$/mois").foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("ChatGPT :").frame(width: 80, alignment: .leading)
                        TextField("20", value: $settings.openaiPlanPrice, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                        Text("$/mois").foregroundStyle(.secondary)
                    }
                }
                .padding(8)
            }
        }
    }
}

// MARK: - Onglet Comparateur « Et si j'avais utilisé… ? »

private struct ComparatorSettingsTab: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var settings: AppSettings

    private let candidates: [(Provider, String, String)] = [
        (.claude, "claude-opus-5-6", "Claude Opus 5.6"),
        (.claude, "claude-sonnet-5-6", "Claude Sonnet 5.6"),
        (.claude, "claude-haiku-5-5", "Claude Haiku 5.5"),
        (.gemini, "gemini-4-carbon", "Gemini 4 Carbon"),
        (.gemini, "gemini-4-neon", "Gemini 4 Neon"),
        (.gemini, "gemini-4-hydrogen", "Gemini 4 Hydrogen"),
        (.gemini, "gemini-3.8-flash", "Gemini 3.8 Flash"),
        (.openai, "gpt-6.3-astra", "GPT-6.3 Astra"),
        (.openai, "gpt-6.2-sol", "GPT-6.2 Sol"),
        (.openai, "gpt-6.1-terra", "GPT-6.1 Terra"),
        (.openai, "gpt-6-luna", "GPT-6 Luna"),
        (.mistral, "mistral-large-3", "Mistral Large 3"),
    ]

    var body: some View {
        let month = store.snapshot.summaries[.month] ?? Summary()
        let totals = month.aggregateTotals
        let actual = month.total
        let rows = candidates.map { (p, model, title) -> (Provider, String, Double) in
            (p, title, PricingBook.shared.simulateCost(totals: totals, model: model, provider: p))
        }.sorted { $0.2 < $1.2 }
        let maxSim = max(rows.map(\.2).max() ?? 1, actual, 1)

        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Comparateur « Et si j'avais utilisé… ? »").font(.title3.bold())
                Text("Simule le coût de tes vrais tokens des 30 derniers jours (\(Fmt.tokens(totals.all)) tok.) sur d'autres modèles.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            GroupBox("Ton coût réel (30 jours) : \(settings.maskCost(Fmt.cost(actual)))") {
                VStack(spacing: 10) {
                    ForEach(rows, id: \.1) { p, title, sim in
                        let diff = actual > 0 ? ((sim - actual) / actual * 100) : 0
                        VStack(spacing: 4) {
                            HStack {
                                Circle().fill(p.color).frame(width: 7, height: 7)
                                Text(title).font(.subheadline.weight(.medium))
                                Spacer()
                                Text(settings.maskCost(Fmt.cost(sim)))
                                    .font(.subheadline.bold()).monospacedDigit()
                                Text(diff >= 0 ? String(format: "+%.0f %%", diff) : String(format: "%.0f %%", diff))
                                    .font(.caption.weight(.semibold)).monospacedDigit()
                                    .foregroundStyle(diff <= 0 ? .green : .orange)
                                    .frame(width: 58, alignment: .trailing)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.08))
                                    Capsule().fill(p.color.gradient)
                                        .frame(width: max(geo.size.width * sim / maxSim, 4))
                                }
                            }
                            .frame(height: 6)
                        }
                    }
                }
                .padding(8)
            }
        }
    }
}

// MARK: - Onglet Système & Export

private struct SystemSettingsTab: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var actions: AppActions
    @EnvironmentObject var updater: AppUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Système, raccourci & exports").font(.title3.bold())

            GroupBox("Général") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Lancer LLM Helper au démarrage", isOn: Binding(
                        get: { actions.isLaunchAtLogin() },
                        set: { _ in actions.toggleLaunchAtLogin() }
                    ))
                    Toggle("Raccourci clavier global ⌥⌘L (ouvrir / fermer)", isOn: $settings.globalHotKeyEnabled)
                }
                .padding(8)
            }

            GroupBox("Export des données") {
                HStack(spacing: 10) {
                    Button { saveExport(ext: "csv", content: store.exportCSV()) } label: {
                        Label("Exporter CSV", systemImage: "tablecells")
                    }
                    Button { saveExport(ext: "json", content: store.exportJSON()) } label: {
                        Label("Exporter JSON", systemImage: "curlybraces")
                    }
                    Spacer()
                    Button("Ouvrir dossier données") { actions.openDataFolder() }
                }
                .padding(8)
            }

            GroupBox("API locale & statusline Claude Code") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Endpoint JSON en lecture seule : http://127.0.0.1:47821/status")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    Button("Copier la commande statusline") {
                        let cmd = "curl -s http://127.0.0.1:47821/status | python3 -c \"import sys,json;d=json.load(sys.stdin);c=d['limits'].get('claude',{});print(' '.join(w['label'][:2]+':'+str(round(w['usedPercent']))+'%' for w in c.get('windows',[])[:2]),'$'+str(d['costs']['today']['total']))\""
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                    }
                    .controlSize(.small)
                }
                .padding(8)
            }

            GroupBox("Mises à jour") {
                HStack {
                    Text("Version actuelle : v\(updater.currentVersion)").font(.subheadline)
                    Spacer()
                    Button("Vérifier maintenant") { actions.checkUpdates() }
                }
                .padding(8)
            }
        }
    }

    private func saveExport(ext: String, content: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "llm-helper-export.\(ext)"
        panel.allowedContentTypes = ext == "csv" ? [.commaSeparatedText] : [.json]
        if panel.runModal() == .OK, let url = panel.url {
            try? Data(content.utf8).write(to: url, options: .atomic)
        }
    }
}

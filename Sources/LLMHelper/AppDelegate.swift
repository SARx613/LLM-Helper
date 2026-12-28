import AppKit
import SwiftUI
import Combine
import ServiceManagement

/// Sérialise les passes de scan (tout en parallélisant les scanners au sein d'une passe)
/// pour éviter tout accès concurrent aux offsets de fichiers lors d'une actualisation manuelle.
private actor ScanCoordinator {
    private let claude = ClaudeScanner()
    private let codex = CodexScanner()
    private let gemini = GeminiScanner()
    private let agy = AntigravityScanner()
    private let extra = ExtraToolsScanner()
    private let agyReader = AntigravityReader()
    private let claudeOAuth = ClaudeOAuthReader()
    private let claudeCookie = ClaudeCookieReader()

    struct Result {
        var codex: ProviderLimits?
        var geminiAccounts: [AccountLimitsSnapshot] = []
        var claudeOAuth: ProviderLimits?
        var claudeCookieAccounts: [AccountLimitsSnapshot] = []
        var claudeDesktopFallback: ProviderLimits?
    }

    func testClaudeAccount(id: String, label: String, cookie: String) async throws -> ProviderLimits {
        await claudeCookie.invalidateCache(accountId: id)
        return try await claudeCookie.fetchAccount(id: id, label: label, cookie: cookie)
    }

    func invalidateClaudeCookie(accountId: String? = nil) async {
        await claudeCookie.invalidateCache(accountId: accountId)
    }

    func run(fetchLimits: Bool, forceRefresh: Bool = false, existingClaudeLimits: ProviderLimits?, emit: @escaping @Sendable ([UsageEvent]) -> Void) async -> Result {
        nonisolated(unsafe) let c = claude
        nonisolated(unsafe) let x = codex
        nonisolated(unsafe) let g = gemini
        nonisolated(unsafe) let a = agy
        nonisolated(unsafe) let e = extra
        let reader = agyReader
        let oauthReader = claudeOAuth
        let cookieReader = claudeCookie

        var out = Result()
        enum TaskResult {
            case gemini([AccountLimitsSnapshot])
            case claudeOAuth(ProviderLimits)
            case claudeCookies([AccountLimitsSnapshot])
        }

        await withTaskGroup(of: TaskResult?.self) { group in
            group.addTask { c.scan(emit: emit); return nil }
            group.addTask { x.scan(emit: emit); return nil }
            group.addTask { g.scan(emit: emit); return nil }
            group.addTask { a.scan(emit: emit); return nil }
            group.addTask { e.scan(emit: emit); return nil }
            if fetchLimits {
                group.addTask {
                    let accs = await reader.fetchAllAccounts()
                    return accs.isEmpty ? nil : .gemini(accs)
                }
                group.addTask {
                    if let l = await oauthReader.fetchLimits(force: forceRefresh) {
                        return .claudeOAuth(l)
                    }
                    return nil
                }
                group.addTask {
                    let accs = await cookieReader.fetchAllAccounts()
                    return accs.isEmpty ? nil : .claudeCookies(accs)
                }
            }
            for await res in group {
                switch res {
                case .gemini(let accs): out.geminiAccounts = accs
                case .claudeOAuth(let l): out.claudeOAuth = l
                case .claudeCookies(let accs): out.claudeCookieAccounts = accs
                case nil: break
                }
            }
        }
        ScanCache.shared.flushIfNeeded()
        out.codex = codex.latestLimits
        if out.claudeOAuth == nil && out.claudeCookieAccounts.isEmpty && fetchLimits {
            out.claudeDesktopFallback = claude.readDesktopLimitsFallback(existing: existingClaudeLimits)
        }
        return out
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let store = UsageStore()
    let awake = AwakeManager()
    let actions = AppActions()
    let updater = AppUpdater()
    private let server = LocalServer()

    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var clickOutsideMonitor: Any?
    private var escapeMonitor: Any?
    private var cancellables = Set<AnyCancellable>()
    private var scanTask: Task<Void, Never>?
    private var labelTimer: Timer?
    private var updateTimer: Timer?
    private var lastLabelSignature = ""
    private var lastDayStart = Calendar.current.startOfDay(for: Date())
    private var showOnLaunch = false

    private let scanner = ScanCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        showOnLaunch = CommandLine.arguments.contains("--show")
        setupMainMenu()
        setupActions()
        installExtensionFiles()
        setupStatusItem()
        setupPopover()
        startServer()
        startScanning()

        Task.detached(priority: .background) {
            await PricingBook.shared.refreshRemote()
            await MainActor.run { self.store.forceRecompute() }
        }

        // Vérification silencieuse des mises à jour GitHub (au démarrage + toutes les 4 h)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.updater.checkForUpdates(silent: true)
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 4 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updater.checkForUpdates(silent: true) }
        }

        store.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.updateLabel() }
            .store(in: &cancellables)
        awake.objectWillChange
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.updateLabel() }
            .store(in: &cancellables)
        labelTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let today = Calendar.current.startOfDay(for: Date())
                if today != self.lastDayStart {
                    self.lastDayStart = today
                    self.store.forceRecompute()
                }
                self.updateLabel()
            }
        }
        updateLabel()

        if showOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.showPopover() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removePopoverMonitors()
        awake.terminate()
    }

    // MARK: - Setup

    /// Menu Édition minimal pour que ⌘C / ⌘V / ⌘X / ⌘A fonctionnent dans les champs texte (app sans storyboard).
    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Édition")
        editMenu.addItem(withTitle: "Couper", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copier", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Coller", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Tout sélectionner", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    private func setupActions() {
        actions.quit = { NSApp.terminate(nil) }
        actions.refresh = { [weak self] in self?.triggerFullRefresh() }
        actions.checkUpdates = { [weak self] in self?.updater.checkForUpdates(silent: false) }
        actions.openDataFolder = { NSWorkspace.shared.open(AppPaths.support) }
        actions.isLaunchAtLogin = { SMAppService.mainApp.status == .enabled }
        actions.toggleLaunchAtLogin = { [weak self] in
            do {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                else { try SMAppService.mainApp.register() }
            } catch { NSLog("LLM Helper: login item: \(error)") }
            self?.store.forceRecompute()
        }
        actions.isNotificationsEnabled = { QuotaNotifier.shared.isEnabled }
        actions.toggleNotifications = { [weak self] in
            QuotaNotifier.shared.isEnabled.toggle()
            self?.store.forceRecompute()
        }
        actions.installExtension = { [weak self] in self?.openExtensionInstall() }
        actions.saveClaudeAccount = { [weak self] label, raw in
            guard let self else { return .failure(ClaudeCookieError.invalidResponse) }
            guard let acc = ClaudeCookieStore.upsertAccount(label: label, rawCookie: raw) else {
                return .failure(ClaudeCookieError.missingCookie)
            }
            self.store.reloadClaudeAccounts()
            do {
                let limits = try await self.scanner.testClaudeAccount(id: acc.id, label: acc.label, cookie: acc.cookie)
                self.store.upsertAccountLimits(.claude, AccountLimitsSnapshot(id: acc.id, label: acc.label, limits: limits, isLocalAuto: false))
                self.store.setLimits(.claude, limits)
                self.updateLabel()
                return .success(limits)
            } catch {
                return .failure(error)
            }
        }
        actions.removeClaudeAccount = { [weak self] id in
            guard let self else { return }
            ClaudeCookieStore.removeAccount(id: id)
            self.store.removeAccountLimits(provider: .claude, id: id)
            self.store.reloadClaudeAccounts()
            Task { await self.scanner.invalidateClaudeCookie(accountId: id) }
        }
        actions.removeAccountSnapshot = { [weak self] provider, id in
            self?.store.removeAccountLimits(provider: provider, id: id)
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.target = self
            b.action = #selector(statusClicked(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "LLM Helper")
        }
    }

    private func setupPopover() {
        popover.behavior = ProcessInfo.processInfo.environment["LLMH_STICKY"] != nil ? .applicationDefined : .transient
        popover.animates = true
        popover.delegate = self
        let root = PopoverView()
            .environmentObject(store)
            .environmentObject(awake)
            .environmentObject(actions)
            .environmentObject(updater)
        let host = NSHostingController(rootView: root)
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
    }

    private func installPopoverMonitors() {
        guard ProcessInfo.processInfo.environment["LLMH_STICKY"] == nil else { return }
        removePopoverMonitors()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                if self?.popover.isShown == true { self?.popover.performClose(nil) }
            }
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, self?.popover.isShown == true {
                self?.popover.performClose(nil)
                return nil
            }
            return event
        }
    }

    private func removePopoverMonitors() {
        if let m = clickOutsideMonitor { NSEvent.removeMonitor(m); clickOutsideMonitor = nil }
        if let m = escapeMonitor { NSEvent.removeMonitor(m); escapeMonitor = nil }
    }

    func popoverDidClose(_ notification: Notification) {
        removePopoverMonitors()
    }

    private func startServer() {
        server.onMessage = { [weak self] msg in
            nonisolated(unsafe) let m = msg
            Task { @MainActor in self?.store.handleWeb(m) }
        }
        server.statusProvider = { [weak self] in
            guard let self else { return "{}" }
            return await MainActor.run { self.store.statusJSON() }
        }
        server.start()
    }

    // MARK: - Scan & actualisation temps réel

    private func runScanPass(fetchLimits: Bool, forceRefresh: Bool = false) async {
        let store = self.store
        let existingClaude = await MainActor.run { store.limits[.claude] }
        let emit: @Sendable ([UsageEvent]) -> Void = { evs in
            Task { @MainActor in store.ingest(evs) }
        }
        let res = await scanner.run(fetchLimits: fetchLimits, forceRefresh: forceRefresh, existingClaudeLimits: existingClaude, emit: emit)
        await MainActor.run {
            if let l = res.codex { store.setLimits(.openai, l) }
            for acc in res.geminiAccounts {
                store.upsertAccountLimits(.gemini, acc)
            }
            if let primary = res.geminiAccounts.first {
                store.setLimits(.gemini, primary.limits)
            }
            if let oauth = res.claudeOAuth {
                store.upsertAccountLimits(.claude, AccountLimitsSnapshot(id: "oauth:claude-code", label: "Claude Code", limits: oauth, isLocalAuto: true))
                store.setLimits(.claude, oauth)
            }
            for acc in res.claudeCookieAccounts {
                store.upsertAccountLimits(.claude, acc)
            }
            if res.claudeOAuth == nil, let firstCookie = res.claudeCookieAccounts.first {
                store.setLimits(.claude, firstCookie.limits)
            } else if res.claudeOAuth == nil && res.claudeCookieAccounts.isEmpty, let fb = res.claudeDesktopFallback {
                store.setLimits(.claude, fb)
            }
        }
    }

    private func startScanning() {
        let store = self.store
        scanTask = Task.detached(priority: .utility) { [weak self] in
            var first = true
            var tick = 0
            while !Task.isCancelled {
                guard let self else { break }
                let doLimits = (tick % 10 == 0)
                await self.runScanPass(fetchLimits: doLimits)
                if first {
                    await MainActor.run { store.finishFirstScan() }
                    first = false
                }
                tick += 1
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func triggerFullRefresh() {
        guard !store.isRefreshing else { return }
        store.isRefreshing = true
        server.bumpRefreshNonce()
        awake.refreshSystemState()

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.runScanPass(fetchLimits: true, forceRefresh: true)
            await MainActor.run {
                self.store.forceRecompute()
                self.updateLabel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    self.store.isRefreshing = false
                }
            }
        }
    }

    // MARK: - Extension navigateur

    private func installExtensionFiles() {
        guard let src = Bundle.main.resourceURL?.appendingPathComponent("extension") else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else { return }
        try? fm.removeItem(at: AppPaths.extensionDir)
        try? fm.copyItem(at: src, to: AppPaths.extensionDir)
    }

    private func openExtensionInstall() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AppPaths.extensionDir.path, forType: .string)
        let browsers = ["Google Chrome", "Brave Browser"]
        for b in browsers where FileManager.default.fileExists(atPath: "/Applications/\(b).app") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", b, b == "Brave Browser" ? "brave://extensions" : "chrome://extensions"]
            try? p.run()
            break
        }
    }

    // MARK: - Barre de menus (icône unique, clic droit = Capot fermé)

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let b = statusItem.button else { return }
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        installPopoverMonitors()
    }

    private func showContextMenu() {
        let menu = NSMenu()
        if awake.isActive {
            let rem = awake.endDate.map { " (\(Fmt.clock(Int($0.timeIntervalSinceNow))))" } ?? " (∞)"
            let stopItem = NSMenuItem(title: "Arrêter Capot fermé\(rem)", action: #selector(menuStop), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
            if awake.endDate != nil {
                let ext = NSMenuItem(title: "Prolonger de 30 min", action: #selector(menuExtend30), keyEquivalent: "")
                ext.target = self
                menu.addItem(ext)
            }
            menu.addItem(.separator())
        }
        let header = NSMenuItem(title: "Capot fermé", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if !awake.lidHelperReady {
            let cfg = NSMenuItem(title: "   Configurer (mot de passe macOS)…", action: #selector(menuConfigureLid), keyEquivalent: "")
            cfg.target = self
            menu.addItem(cfg)
        } else {
            for (title, d) in [("30 min", 1800.0), ("1 heure", 3600.0), ("2 heures", 7200.0), ("Illimité", nil)] as [(String, TimeInterval?)] {
                let item = NSMenuItem(title: "   " + title, action: #selector(menuStart(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = d.map { NSNumber(value: $0) }
                menu.addItem(item)
            }
            let custom = NSMenuItem(title: "   Durée personnalisée…", action: #selector(menuCustomDuration), keyEquivalent: "")
            custom.target = self
            menu.addItem(custom)
        }
        menu.addItem(.separator())
        let refreshItem = NSMenuItem(title: "Actualiser", action: #selector(menuRefresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)
        let quit = NSMenuItem(title: "Quitter", action: #selector(menuQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuStart(_ sender: NSMenuItem) {
        let dur = (sender.representedObject as? NSNumber)?.doubleValue
        awake.start(duration: dur)
    }

    @objc private func menuExtend30() { awake.extend(by: 1800) }
    @objc private func menuStop() { awake.stop() }
    @objc private func menuConfigureLid() { awake.installLidHelper() }
    @objc private func menuRefresh() { triggerFullRefresh() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    @objc private func menuCustomDuration() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Capot fermé — durée personnalisée"
        alert.informativeText = "Indique le nombre de minutes :"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let lastMin = UserDefaults.standard.integer(forKey: "awake.customMinutes")
        input.stringValue = "\(lastMin > 0 ? lastMin : 90)"
        alert.accessoryView = input
        alert.addButton(withTitle: "Démarrer")
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() == .alertFirstButtonReturn {
            let mins = max(Int(input.stringValue.trimmingCharacters(in: .whitespaces)) ?? 90, 1)
            UserDefaults.standard.set(mins, forKey: "awake.customMinutes")
            awake.start(duration: TimeInterval(mins * 60))
        }
    }

    private func updateLabel() {
        guard let button = statusItem.button else { return }
        let today = store.snapshot.summaries[.today] ?? Summary()
        let week = store.snapshot.summaries[.week] ?? Summary()
        var badges: [MenuBadge] = []
        var tips: [String] = []
        func tag(_ label: String) -> String {
            let l = label.lowercased()
            if l.contains("5 h") { return "5h" }
            if l.contains("semaine") || l.contains("week") { return "7j" }
            if l.contains("mois") { return "30j" }
            return String(label.prefix(3))
        }
        func tipLine(_ w: LimitWindow) -> String {
            let reset = w.resetsAt.map { " · reset dans \(Fmt.countdown(to: $0)) (\(Fmt.resetClock($0)))" } ?? ""
            return "  \(w.label) : \(Int(w.effectivePercent().rounded())) % utilisé\(reset)"
        }
        for p in Provider.allCases {
            guard store.isConnected(p) else { continue }
            if let l = store.limits[p], !l.windows.isEmpty {
                let sourceWindows: [LimitWindow]
                if p == .gemini, l.windows.contains(where: { $0.group == "Gemini" }) {
                    sourceWindows = l.windows.filter { $0.group == "Gemini" }
                } else {
                    sourceWindows = l.windows
                }
                var rows: [(pct: Double, tag: String)] = sourceWindows.map { ($0.effectivePercent(), tag($0.label)) }
                rows.sort { a, b in
                    let rank: (String) -> Int = { $0 == "5h" ? 0 : ($0 == "7j" ? 1 : 2) }
                    return rank(a.tag) < rank(b.tag)
                }
                let shown = Array(rows.prefix(2))
                badges.append(MenuBadge(id: p.rawValue, symbol: p.symbol,
                                        lines: shown.map { "\(Int($0.pct.rounded()))%" }, tags: shown.map { $0.tag }))
                tips.append(p.name + (l.source == "antigravity" ? " (Antigravity)" : "") + "\n" + l.windows.map(tipLine).joined(separator: "\n"))
            } else if (week.providers[p]?.cost ?? 0) > 0 {
                let t = today.providers[p]
                badges.append(MenuBadge(id: p.rawValue, symbol: p.symbol,
                                        lines: [Fmt.barCost(t?.cost ?? 0), Fmt.tokens(t?.totals.all ?? 0).replacingOccurrences(of: " ", with: "")],
                                        tags: ["auj.", "tok."]))
                tips.append("\(p.name) : \(Fmt.cost(t?.cost ?? 0)) aujourd'hui")
            }
        }
        if awake.isActive {
            let t = awake.endDate.map { Fmt.clock(Int($0.timeIntervalSinceNow)) } ?? "∞"
            tips.append("Capot fermé actif : \(t)")
        }
        tips.append("Total aujourd'hui : \(Fmt.cost(today.total))\nClic droit : Capot fermé")
        let label = MenuBarLabel(badges: badges, cost: badges.isEmpty ? Fmt.barCost(today.total) : nil, lidActive: awake.isActive)
        let sig = badges.map { $0.id + $0.lines.joined() + $0.tags.joined() }.joined()
            + (badges.isEmpty ? Fmt.barCost(today.total) : "")
            + (awake.isActive ? "LID1" : "LID0")
        guard sig != lastLabelSignature else { return }
        lastLabelSignature = sig

        let renderer = ImageRenderer(content: label)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        if let img = renderer.nsImage {
            if let path = ProcessInfo.processInfo.environment["LLMH_LABEL_PNG"],
               let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
            img.isTemplate = true
            button.image = img
            button.imagePosition = .imageOnly
        }
        button.toolTip = tips.joined(separator: "\n\n")
    }
}

import AppKit
import SwiftUI
import Combine
import ServiceManagement

/// Sérialise les passes de scan (tout en parallélisant les 4 scanners au sein d'une passe)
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

    func testClaudeCookie() async throws -> ProviderLimits {
        await claudeCookie.invalidateCache()
        return try await claudeCookie.fetchLimitsThrowing()
    }

    func invalidateClaudeCookie() async {
        await claudeCookie.invalidateCache()
    }

    func run(fetchLimits: Bool, forceRefresh: Bool = false, existingClaudeLimits: ProviderLimits?, emit: @escaping @Sendable ([UsageEvent]) -> Void) async -> (codex: ProviderLimits?, gemini: ProviderLimits?, claude: ProviderLimits?) {
        nonisolated(unsafe) let c = claude
        nonisolated(unsafe) let x = codex
        nonisolated(unsafe) let g = gemini
        nonisolated(unsafe) let a = agy
        nonisolated(unsafe) let e = extra
        let reader = agyReader
        let oauthReader = claudeOAuth
        let cookieReader = claudeCookie

        var geminiLimits: ProviderLimits?
        var liveClaudeLimits: ProviderLimits?
        await withTaskGroup(of: (Provider, ProviderLimits)?.self) { group in
            group.addTask { c.scan(emit: emit); return nil }
            group.addTask { x.scan(emit: emit); return nil }
            group.addTask { g.scan(emit: emit); return nil }
            group.addTask { a.scan(emit: emit); return nil }
            group.addTask { e.scan(emit: emit); return nil }
            if fetchLimits {
                group.addTask {
                    if let r = await reader.fetchLimits() { return (.gemini, r) }
                    return nil
                }
                group.addTask {
                    if let r = await oauthReader.fetchLimits(force: forceRefresh) { return (.claude, r) }
                    if let r = await cookieReader.fetchLimits() { return (.claude, r) }
                    return nil
                }
            }
            for await res in group {
                if let (p, r) = res {
                    if p == .gemini { geminiLimits = r }
                    if p == .claude { liveClaudeLimits = r }
                }
            }
        }
        ScanCache.shared.flushIfNeeded()
        let finalClaude: ProviderLimits?
        if let lc = liveClaudeLimits {
            finalClaude = lc
        } else {
            finalClaude = fetchLimits ? claude.readDesktopLimitsFallback(existing: existingClaudeLimits) : nil
        }
        return (codex.latestLimits, geminiLimits, finalClaude)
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
    private var cupItem: NSStatusItem!
    private var cupLevel: CGFloat = 0
    private var cupTarget: CGFloat = 0
    private var cupTimer: Timer?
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

    // Coordinateur de scan (garde les offsets incrémentaux et empêche les accès concurrents)
    private let scanner = ScanCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        showOnLaunch = CommandLine.arguments.contains("--show")
        setupMainMenu()
        setupActions()
        installExtensionFiles()
        setupCupItem()      // créée en premier = placée à droite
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
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.updateCup() }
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
                self.updateCup()
            }
        }
        updateLabel()
        updateCup()

        if let t = ProcessInfo.processInfo.environment["LLMH_TEST_CAFFEINE"], let secs = Double(t) { awake.start(.caffeine, duration: secs) }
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
        actions.saveClaudeCookie = { [weak self] raw in
            guard let self else { return .failure(ClaudeCookieError.invalidResponse) }
            ClaudeCookieStore.save(raw)
            self.store.hasClaudeCookie = ClaudeCookieStore.isConfigured
            do {
                let limits = try await self.scanner.testClaudeCookie()
                self.store.setLimits(.claude, limits)
                self.updateLabel()
                return .success(limits)
            } catch {
                return .failure(error)
            }
        }
        actions.clearClaudeCookie = { [weak self] in
            guard let self else { return }
            ClaudeCookieStore.clear()
            self.store.hasClaudeCookie = false
            Task { await self.scanner.invalidateClaudeCookie() }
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

    private func setupCupItem() {
        cupItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let b = cupItem.button else { return }
        b.target = self
        b.action = #selector(cupClicked(_:))
        b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        b.image = CupIcon.image(level: 0, steam: 0)
        b.imagePosition = .imageLeft
        b.toolTip = "Caffeine : clic = rester éveillé · clic droit = durée / capot fermé"
    }

    @objc private func cupClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false) {
            showContextMenu(on: cupItem)
        } else if awake.isActive {
            awake.stop()
        } else {
            awake.start(.caffeine, duration: nil)
        }
    }

    /// Anime le remplissage de la tasse vers l'état voulu (≈ 0,5 s).
    private func updateCup() {
        guard let b = cupItem?.button else { return }
        let active = awake.isActive
        cupTarget = active ? 1 : 0
        if awake.mode == .lid {
            cupTimer?.invalidate(); cupLevel = cupTarget
            let img = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: "Capot fermé")
            img?.isTemplate = true
            b.image = img
        } else if cupLevel != cupTarget, cupTimer == nil {
            cupTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
                Task { @MainActor in
                    guard let self, let btn = self.cupItem.button else { t.invalidate(); return }
                    let step: CGFloat = 0.06
                    if self.cupLevel < self.cupTarget { self.cupLevel = min(self.cupLevel + step, self.cupTarget) }
                    else { self.cupLevel = max(self.cupLevel - step, self.cupTarget) }
                    btn.image = CupIcon.image(level: self.cupLevel, steam: max(0, (self.cupLevel - 0.6) / 0.4))
                    if self.cupLevel == self.cupTarget { t.invalidate(); self.cupTimer = nil }
                }
            }
        } else if cupTimer == nil {
            b.image = CupIcon.image(level: cupLevel, steam: cupLevel >= 1 ? 1 : 0)
        }
        var title = ""
        if let end = awake.endDate {
            let s = Int(end.timeIntervalSinceNow)
            title = s >= 3600 ? "\(s / 3600)h\(String(format: "%02d", (s % 3600) / 60))" : "\(max(s / 60, 1))m"
        }
        b.attributedTitle = NSAttributedString(string: title.isEmpty ? "" : " " + title,
                                               attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .heavy)])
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
        // Ferme le popover dès qu'on clique n'importe où hors de la fenêtre (bureau, autre app…)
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
            if let l = res.gemini { store.setLimits(.gemini, l) }
            if let l = res.claude { store.setLimits(.claude, l) }
        }
    }

    private func startScanning() {
        let store = self.store
        scanTask = Task.detached(priority: .utility) { [weak self] in
            var first = true
            var tick = 0
            while !Task.isCancelled {
                guard let self else { break }
                // Limites Antigravity + Claude Desktop toutes les ~30 s (10 ticks de 3 s)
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

    /// Actualisation manuelle complète : scan immédiat local + Antigravity + signal vers l'extension navigateur.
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
                // Petite pause pour que l'animation du bouton soit bien visible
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

    // MARK: - Barre de menus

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

    private final class StartBox: NSObject {
        let mode: AwakeMode
        let duration: TimeInterval?
        init(_ m: AwakeMode, _ d: TimeInterval?) { mode = m; duration = d }
    }

    private func showContextMenu(on item: NSStatusItem? = nil) {
        let target: NSStatusItem = item ?? statusItem
        let menu = NSMenu()
        if awake.isActive {
            let item = NSMenuItem(title: "Arrêter l'éveil (\(awake.mode?.title ?? ""))", action: #selector(menuStop), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            menu.addItem(.separator())
        }
        for mode in [AwakeMode.caffeine, .lid] {
            let header = NSMenuItem(title: mode.title, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for (title, d) in [("15 min", 900.0), ("30 min", 1800.0), ("1 heure", 3600.0), ("2 heures", 7200.0), ("4 heures", 14400.0), ("Illimité", nil)] as [(String, TimeInterval?)] {
                let item = NSMenuItem(title: "   " + title, action: #selector(menuStart(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = StartBox(mode, d)
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        let quit = NSMenuItem(title: "Quitter", action: #selector(menuQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        target.menu = menu
        target.button?.performClick(nil)
        target.menu = nil
    }

    @objc private func menuStart(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? StartBox else { return }
        awake.start(box.mode, duration: box.duration)
    }
    @objc private func menuStop() { awake.stop() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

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
        func groupTag(_ g: String) -> String { g.hasPrefix("Claude") ? "Claude" : g.hasPrefix("Gemini") ? "Gemini" : String(g.prefix(5)) }
        func tipLine(_ w: LimitWindow) -> String {
            let reset = w.resetsAt.map { " · reset dans \(Fmt.countdown(to: $0))" } ?? ""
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
                // Même ordre que Claude : 5h en haut, 7j en bas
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
        tips.append("Total aujourd'hui : \(Fmt.cost(today.total))")
        let label = MenuBarLabel(badges: badges, cost: badges.isEmpty ? Fmt.barCost(today.total) : nil)
        let sig = badges.map { $0.id + $0.lines.joined() + $0.tags.joined() }.joined() + (badges.isEmpty ? Fmt.barCost(today.total) : "")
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

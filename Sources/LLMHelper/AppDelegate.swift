import AppKit
import SwiftUI
import Combine
import ServiceManagement

/// Sérialise les passes de scan (tout en parallélisant les scanners au sein d'une passe).
private actor ScanCoordinator {
    private let claude = ClaudeScanner()
    private let codex = CodexScanner()
    private let gemini = GeminiScanner()
    private let agy = AntigravityScanner()
    private let extra = ExtraToolsScanner()
    private let agyReader = AntigravityReader()
    private let claudeOAuth = ClaudeOAuthReader()
    private let claudeCookie = ClaudeCookieReader()
    private let universalReader = UniversalAccountReader()
    private let statusMonitor = ProviderStatusMonitor()

    struct Result {
        var codex: ProviderLimits?
        var geminiAccounts: [AccountLimitsSnapshot] = []
        var claudeOAuth: ProviderLimits?
        var claudeCookieAccounts: [AccountLimitsSnapshot] = []
        var extraAccounts: [AccountLimitsSnapshot] = []
        var claudeDesktopFallback: ProviderLimits?
        var health: [Provider: ProviderHealth]?
    }

    func testAccount(_ acc: SavedAccount) async throws -> ProviderLimits {
        if acc.provider == .claude && acc.authKind == .cookie {
            await claudeCookie.invalidateCache(accountId: acc.id)
        }
        return try await universalReader.fetch(acc, claudeReader: claudeCookie)
    }

    func invalidateClaudeCookie(accountId: String? = nil) async {
        await claudeCookie.invalidateCache(accountId: accountId)
    }

    func run(fetchLimits: Bool, fetchHealth: Bool, forceRefresh: Bool = false, existingClaudeLimits: ProviderLimits?, emit: @escaping @Sendable ([UsageEvent]) -> Void) async -> Result {
        nonisolated(unsafe) let c = claude
        nonisolated(unsafe) let x = codex
        nonisolated(unsafe) let g = gemini
        nonisolated(unsafe) let a = agy
        nonisolated(unsafe) let e = extra
        let reader = agyReader
        let oauthReader = claudeOAuth
        let cookieReader = claudeCookie
        let uniReader = universalReader
        let healthMon = statusMonitor

        var out = Result()
        enum TaskResult {
            case gemini([AccountLimitsSnapshot])
            case claudeOAuth(ProviderLimits)
            case claudeCookies([AccountLimitsSnapshot])
            case extra([AccountLimitsSnapshot])
            case health([Provider: ProviderHealth])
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
                    if let l = await oauthReader.fetchLimits(force: forceRefresh) { return .claudeOAuth(l) }
                    return nil
                }
                group.addTask {
                    let accs = await cookieReader.fetchAllAccounts()
                    return accs.isEmpty ? nil : .claudeCookies(accs)
                }
                group.addTask {
                    let accs = await uniReader.fetchAllNonClaude(claudeReader: cookieReader)
                    return accs.isEmpty ? nil : .extra(accs)
                }
            }
            if fetchHealth {
                group.addTask {
                    let h = await healthMon.checkAll()
                    return h.isEmpty ? nil : .health(h)
                }
            }
            for await res in group {
                switch res {
                case .gemini(let accs): out.geminiAccounts = accs
                case .claudeOAuth(let l): out.claudeOAuth = l
                case .claudeCookies(let accs): out.claudeCookieAccounts = accs
                case .extra(let accs): out.extraAccounts = accs
                case .health(let h): out.health = h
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
    let settings = AppSettings.shared
    let news = ModelNewsStore.shared
    let awake = AwakeManager()
    let actions = AppActions()
    let updater = AppUpdater()
    private let server = LocalServer()
    private let desktopWidget = DesktopWidgetController()

    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var newsWindow: NSWindow?
    private var benchmarksWindow: NSWindow?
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
            await ModelNewsStore.shared.refreshFeeds()
            await MainActor.run { self.store.forceRecompute() }
        }

        // Vérification silencieuse des mises à jour GitHub (au démarrage + toutes les 4 h)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.updater.checkForUpdates(silent: true)
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 4 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updater.checkForUpdates(silent: true)
                await PricingBook.shared.refreshRemote()
                await ModelNewsStore.shared.refreshFeeds()
            }
        }

        store.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.updateLabel() }
            .store(in: &cancellables)
        awake.objectWillChange
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.updateLabel() }
            .store(in: &cancellables)
        settings.objectWillChange
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateLabel()
                self.desktopWidget.setVisible(self.settings.showDesktopWidget, store: self.store, settings: self.settings) {
                    self.showPopover()
                }
                self.syncHotKey()
            }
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
        syncHotKey()
        desktopWidget.setVisible(settings.showDesktopWidget, store: store, settings: settings) { [weak self] in
            self?.showPopover()
        }
        updateLabel()

        if showOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.showPopover() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removePopoverMonitors()
        GlobalHotKey.shared.unregister()
        awake.terminate()
    }

    private func syncHotKey() {
        GlobalHotKey.shared.register(enabled: settings.globalHotKeyEnabled) { [weak self] in
            guard let self else { return }
            if self.popover.isShown { self.popover.performClose(nil) }
            else { self.showPopover() }
        }
    }

    // MARK: - Setup

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(title: "Paramètres…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appItem.submenu = appMenu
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
        actions.openSettings = { [weak self] in self?.openSettingsWindow() }
        actions.openNews = { [weak self] in self?.openNewsWindow() }
        actions.openBenchmarks = { [weak self] in self?.openBenchmarksWindow() }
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
        actions.saveAccount = { [weak self] provider, label, authKind, raw in
            guard let self else { return .failure(AccountReaderError.network("App fermée")) }
            guard let acc = AccountsStore.upsert(provider: provider, label: label, authKind: authKind, rawSecret: raw) else {
                return .failure(AccountReaderError.invalidCredentials)
            }
            self.store.reloadAccounts()
            do {
                let limits = try await self.scanner.testAccount(acc)
                self.store.upsertAccountLimits(provider, AccountLimitsSnapshot(id: acc.id, label: acc.label, limits: limits, isLocalAuto: false, provider: provider))
                self.store.setLimits(provider, limits)
                self.updateLabel()
                return .success(limits)
            } catch {
                return .failure(error)
            }
        }
        actions.removeSavedAccount = { [weak self] id in
            guard let self else { return }
            let acc = self.store.savedAccounts.first { $0.id == id }
            AccountsStore.remove(id: id)
            if let acc {
                self.store.removeAccountLimits(provider: acc.provider, id: id)
            }
            self.store.reloadAccounts()
            if acc?.provider == .claude {
                Task { await self.scanner.invalidateClaudeCookie(accountId: id) }
            }
            self.updateLabel()
        }
        actions.removeAccountSnapshot = { [weak self] provider, id in
            self?.store.removeAccountLimits(provider: provider, id: id)
            self?.updateLabel()
        }
        actions.importBrowserCookies = { [weak self] in
            guard let self else { return 0 }
            let found = await Task.detached(priority: .userInitiated) { BrowserCookieImporter.scanAll() }.value
            var imported = 0
            for item in found {
                let alreadyExists = self.store.savedAccounts.contains {
                    $0.provider == item.provider && $0.secret == item.cookieValue
                }
                if alreadyExists { continue }
                guard let acc = AccountsStore.upsert(provider: item.provider, label: item.label, authKind: .cookie, rawSecret: item.cookieValue) else { continue }
                if let limits = try? await self.scanner.testAccount(acc) {
                    self.store.upsertAccountLimits(item.provider, AccountLimitsSnapshot(id: acc.id, label: acc.label, limits: limits, isLocalAuto: false, provider: item.provider))
                    imported += 1
                } else {
                    AccountsStore.remove(id: acc.id)
                }
            }
            self.store.reloadAccounts()
            self.updateLabel()
            return imported
        }
    }

    func openSettingsWindow() {
        if popover.isShown { popover.performClose(nil) }
        if settingsWindow == nil {
            let view = SettingsView()
                .environmentObject(store)
                .environmentObject(settings)
                .environmentObject(actions)
                .environmentObject(updater)
            let host = NSHostingController(rootView: view)
            let win = NSWindow(contentViewController: host)
            win.title = "Paramètres — LLM Helper"
            win.styleMask = [.titled, .closable, .miniaturizable]
            win.isReleasedWhenClosed = false
            win.center()
            settingsWindow = win
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openNewsWindow() {
        if popover.isShown { popover.performClose(nil) }
        if newsWindow == nil {
            let view = NewsFeedWindowView()
                .environmentObject(news)
            let host = NSHostingController(rootView: view)
            let win = NSWindow(contentViewController: host)
            win.title = "Actualités IA & Modèles — LLM Helper"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.isReleasedWhenClosed = false
            win.setContentSize(NSSize(width: 720, height: 580))
            win.minSize = NSSize(width: 640, height: 500)
            win.center()
            newsWindow = win
        }
        newsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openBenchmarksWindow() {
        if popover.isShown { popover.performClose(nil) }
        if benchmarksWindow == nil {
            let view = BenchmarksWindowView()
                .environmentObject(store)
            let host = NSHostingController(rootView: view)
            let win = NSWindow(contentViewController: host)
            win.title = "Benchmarks & Guide des modèles — LLM Helper"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.isReleasedWhenClosed = false
            win.setContentSize(NSSize(width: 920, height: 720))
            win.minSize = NSSize(width: 780, height: 580)
            win.center()
            benchmarksWindow = win
        }
        benchmarksWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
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
            .environmentObject(settings)
            .environmentObject(news)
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

    func popoverDidClose(_ notification: Notification) { removePopoverMonitors() }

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

    private func runScanPass(fetchLimits: Bool, fetchHealth: Bool, forceRefresh: Bool = false) async {
        let store = self.store
        let existingClaude = await MainActor.run { store.limits[.claude] }
        let emit: @Sendable ([UsageEvent]) -> Void = { evs in
            Task { @MainActor in store.ingest(evs) }
        }
        let res = await scanner.run(fetchLimits: fetchLimits, fetchHealth: fetchHealth, forceRefresh: forceRefresh, existingClaudeLimits: existingClaude, emit: emit)
        await MainActor.run {
            if let h = res.health { store.setHealth(h) }
            if let l = res.codex { store.setLimits(.openai, l) }
            for acc in res.geminiAccounts { store.upsertAccountLimits(.gemini, acc) }
            if let primary = res.geminiAccounts.first { store.setLimits(.gemini, primary.limits) }
            if let oauth = res.claudeOAuth {
                store.upsertAccountLimits(.claude, AccountLimitsSnapshot(id: "oauth:claude-code", label: "Claude Code", limits: oauth, isLocalAuto: true, provider: .claude))
                store.setLimits(.claude, oauth)
            }
            for acc in res.claudeCookieAccounts { store.upsertAccountLimits(.claude, acc) }
            for acc in res.extraAccounts {
                if let p = acc.provider { store.upsertAccountLimits(p, acc) }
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
                let doLimits = (tick % 10 == 0)    // ~30 s
                let doHealth = (tick % 200 == 0)   // ~10 min
                await self.runScanPass(fetchLimits: doLimits, fetchHealth: doHealth)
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
            await self.runScanPass(fetchLimits: true, fetchHealth: true, forceRefresh: true)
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
        let newsItem = NSMenuItem(title: "Actualités IA…", action: #selector(menuOpenNews), keyEquivalent: "")
        newsItem.target = self
        menu.addItem(newsItem)
        let benchItem = NSMenuItem(title: "Benchmarks & modèles…", action: #selector(menuOpenBenchmarks), keyEquivalent: "")
        benchItem.target = self
        menu.addItem(benchItem)
        let settingsItem = NSMenuItem(title: "Paramètres…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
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

    @objc private func menuStart(_ sender: NSMenuItem) { awake.start(duration: (sender.representedObject as? NSNumber)?.doubleValue) }
    @objc private func menuExtend30() { awake.extend(by: 1800) }
    @objc private func menuStop() { awake.stop() }
    @objc private func menuConfigureLid() { awake.installLidHelper() }
    @objc private func menuOpenNews() {
        settings.lastSeenNewsCount = news.items.count
        openNewsWindow()
    }
    @objc private func menuOpenBenchmarks() { openBenchmarksWindow() }
    @objc private func menuOpenSettings() { openSettingsWindow() }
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
            let pct = settings.showRemainingPercent ? w.remainingPercent() : w.effectivePercent()
            let word = settings.showRemainingPercent ? "restant" : "utilisé"
            let reset = w.resetsAt.map { " · reset dans \(Fmt.countdown(to: $0)) (\(Fmt.resetClock($0)))" } ?? ""
            return "  \(w.label) : \(Int(pct.rounded())) % \(word)\(reset)"
        }

        // Sélection des comptes selon les préférences (Auto / 1..4 / Tous, épinglés ou plus urgents)
        var candidates = store.allAccountSnapshots()
        if settings.menuBarSelectionMode == .pinned && !settings.pinnedAccountIds.isEmpty {
            candidates = candidates.filter { settings.isPinned($0.id) }
        } else {
            // Mode auto : priorité aux comptes avec de vraies fenêtres, triés par % utilisé décroissant
            candidates.sort { a, b in
                let aMax = a.limits.windows.map { $0.effectivePercent() }.max() ?? 0
                let bMax = b.limits.windows.map { $0.effectivePercent() }.max() ?? 0
                if abs(aMax - bMax) > 1 { return aMax > bMax }
                return (a.provider?.rawValue ?? "") < (b.provider?.rawValue ?? "")
            }
        }
        let maxCount = settings.menuBarMaxAccounts == 0 ? 2 : settings.menuBarMaxAccounts
        let selected = Array(candidates.prefix(maxCount))

        for acc in selected {
            guard let p = acc.provider else { continue }
            let sourceWindows: [LimitWindow] = {
                if p == .gemini, acc.limits.windows.contains(where: { $0.group == "Gemini" }) {
                    return acc.limits.windows.filter { $0.group == "Gemini" }
                }
                return acc.limits.windows
            }()
            var rows: [(pct: Double, tag: String)] = sourceWindows.map {
                (settings.showRemainingPercent ? $0.remainingPercent() : $0.effectivePercent(), tag($0.label))
            }
            rows.sort { a, b in
                let rank: (String) -> Int = { $0 == "5h" ? 0 : ($0 == "7j" ? 1 : 2) }
                return rank(a.tag) < rank(b.tag)
            }
            let shown = Array(rows.prefix(2))
            badges.append(MenuBadge(id: acc.id, symbol: p.symbol,
                                    lines: shown.map { "\(Int($0.pct.rounded()))%" },
                                    tags: shown.map { $0.tag },
                                    providerId: p.rawValue))
            let title = settings.maskLabel(acc.label)
            tips.append("\(p.name) · \(title)\n" + acc.limits.windows.map(tipLine).joined(separator: "\n"))
        }

        if awake.isActive {
            let t = awake.endDate.map { Fmt.clock(Int($0.timeIntervalSinceNow)) } ?? "∞"
            tips.append("Capot fermé actif : \(t)")
        }
        tips.append("Total aujourd'hui : \(settings.maskCost(Fmt.cost(today.total)))\nClic droit : Capot fermé · ⌥⌘L")
        let label = MenuBarLabel(
            badges: badges,
            cost: badges.isEmpty ? settings.maskCost(Fmt.barCost(today.total)) : nil,
            lidActive: awake.isActive
        )
        var sigParts = badges.map { $0.id + $0.lines.joined() + $0.tags.joined() }
        if badges.isEmpty { sigParts.append(settings.maskCost(Fmt.barCost(today.total))) }
        sigParts.append(awake.isActive ? "LID1" : "LID0")
        sigParts.append(settings.showRemainingPercent ? "REM" : "USED")
        sigParts.append(settings.privacyMode ? "PRIV" : "PUB")
        let sig = sigParts.joined(separator: "|")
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

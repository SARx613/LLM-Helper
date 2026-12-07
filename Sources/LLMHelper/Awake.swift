import Foundation
import IOKit.pwr_mgt
import AppKit

enum AwakeMode: String, Codable {
    case caffeine   // empêche la veille (écran ouvert)
    case lid        // empêche la veille même capot fermé (pmset disablesleep)

    var title: String { self == .caffeine ? "Caffeine" : "Capot fermé" }
    var icon: String { self == .caffeine ? "cup.and.saucer.fill" : "laptopcomputer" }
}

/// Sérialise tous les appels `pmset -a disablesleep` pour éviter toute course critique
/// lors d'un enchaînement rapide arrêt → redémarrage.
private actor PmsetQueue {
    func setSleepDisabled(_ enabled: Bool) -> (ok: Bool, actual: Bool) {
        let target = enabled ? 1 : 0
        var ok = AwakeManager.runPmset(target)
        var actual = AwakeManager.readSleepDisabled()
        if actual != enabled {
            ok = AwakeManager.runPmset(target)
            actual = AwakeManager.readSleepDisabled()
        }
        return (ok && actual == enabled, actual)
    }

    func readState() -> (disabled: Bool, ready: Bool) {
        (AwakeManager.readSleepDisabled(), AwakeManager.checkHelper())
    }
}

@MainActor
final class AwakeManager: ObservableObject {
    @Published private(set) var mode: AwakeMode?
    @Published private(set) var startDate: Date?
    @Published private(set) var endDate: Date?          // nil = illimité
    @Published private(set) var lidHelperReady = false
    @Published private(set) var systemSleepDisabled = false
    @Published var errorMessage: String?
    @Published var keepDisplayOn: Bool {
        didSet { UserDefaults.standard.set(keepDisplayOn, forKey: "keepDisplayOn") }
    }

    private var assertionIDs: [IOPMAssertionID] = []
    private var timer: Timer?
    private var tickCount = 0
    private let defaults = UserDefaults.standard
    private let pmsetQueue = PmsetQueue()
    private var pmsetGeneration = 0

    var isActive: Bool { mode != nil }
    /// Mode capot fermé actif sans qu'il vienne de nous (ex. ancien `awake-on` dans le terminal).
    var externalLidActive: Bool { systemSleepDisabled && mode != .lid }

    init() {
        keepDisplayOn = UserDefaults.standard.object(forKey: "keepDisplayOn") as? Bool ?? true
        restore()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        refreshSystemState()
    }

    // MARK: - Actions

    func start(_ newMode: AwakeMode, duration: TimeInterval?) {
        errorMessage = nil
        let wasLid = mode == .lid
        releaseAssertions()
        let now = Date()
        let end = duration.map { now.addingTimeInterval($0) }

        switch newMode {
        case .caffeine:
            if wasLid { applySleepDisabled(false) }
            createAssertions(preventSystemSleep: false)
            commit(newMode, start: now, end: end)
        case .lid:
            guard lidHelperReady else {
                errorMessage = "Configuration unique requise pour le mode capot fermé."
                return
            }
            // Pendant que le capot est fermé, on empêche la veille système (idle + forcée).
            createAssertions(preventSystemSleep: true)
            commit(newMode, start: now, end: end)
            applySleepDisabled(true, revertOnFailure: true)
        }
    }

    func extend(by seconds: TimeInterval) {
        guard isActive, let end = endDate else { return }
        endDate = max(end, Date()).addingTimeInterval(seconds)
        persist()
    }

    func stop() {
        let wasLid = mode == .lid
        releaseAssertions()
        mode = nil; startDate = nil; endDate = nil
        persist()
        if wasLid {
            applySleepDisabled(false)
        }
    }

    /// Désactive un `SleepDisabled 1` laissé par ailleurs (remplace `awake-off`).
    func disableExternalLid() {
        pmsetGeneration += 1
        let gen = pmsetGeneration
        Task {
            let res = await pmsetQueue.setSleepDisabled(false)
            guard gen == self.pmsetGeneration else { return }
            self.systemSleepDisabled = res.actual
            if !res.ok { self.errorMessage = "Configure d'abord le mode capot fermé (une seule fois)." }
        }
    }

    private func applySleepDisabled(_ enabled: Bool, revertOnFailure: Bool = false) {
        pmsetGeneration += 1
        let gen = pmsetGeneration
        Task {
            let res = await pmsetQueue.setSleepDisabled(enabled)
            guard gen == self.pmsetGeneration else { return }
            self.systemSleepDisabled = res.actual
            if revertOnFailure && !res.ok {
                self.errorMessage = "Impossible d'activer le mode capot fermé (droits sudo)."
                self.releaseAssertions()
                self.mode = nil; self.startDate = nil; self.endDate = nil
                self.persist()
            }
        }
    }

    func terminate() {
        releaseAssertions()
        if mode == .lid { _ = AwakeManager.runPmset(0) }
        defaults.removeObject(forKey: "awake.mode")
    }

    // MARK: - Interne

    private func commit(_ m: AwakeMode, start: Date, end: Date?) {
        mode = m; startDate = start; endDate = end
        persist()
    }

    private func createAssertions(preventSystemSleep: Bool) {
        var types = [kIOPMAssertionTypePreventUserIdleSystemSleep as String]
        if preventSystemSleep { types.append(kIOPMAssertionTypePreventSystemSleep as String) }
        if keepDisplayOn && !preventSystemSleep { types.append(kIOPMAssertionTypePreventUserIdleDisplaySleep as String) }
        for t in types {
            var id = IOPMAssertionID(0)
            let r = IOPMAssertionCreateWithName(t as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "LLM Helper – éveil" as CFString, &id)
            if r == kIOReturnSuccess { assertionIDs.append(id) }
        }
    }

    private func releaseAssertions() {
        for id in assertionIDs { IOPMAssertionRelease(id) }
        assertionIDs.removeAll()
    }

    private func tick() {
        if let end = endDate, Date() >= end { stop() }
        tickCount += 1
        if tickCount % 5 == 0 { refreshSystemState() }
    }

    func refreshSystemState() {
        Task {
            let state = await pmsetQueue.readState()
            self.systemSleepDisabled = state.disabled
            self.lidHelperReady = state.ready
        }
    }

    private func persist() {
        if let m = mode {
            defaults.set(m.rawValue, forKey: "awake.mode")
            defaults.set(startDate?.timeIntervalSince1970, forKey: "awake.start")
            if let e = endDate { defaults.set(e.timeIntervalSince1970, forKey: "awake.end") }
            else { defaults.removeObject(forKey: "awake.end") }
        } else {
            defaults.removeObject(forKey: "awake.mode")
            defaults.removeObject(forKey: "awake.start")
            defaults.removeObject(forKey: "awake.end")
        }
    }

    private func restore() {
        guard let raw = defaults.string(forKey: "awake.mode"), let m = AwakeMode(rawValue: raw) else { return }
        let end = defaults.object(forKey: "awake.end") as? Double
        let start = defaults.object(forKey: "awake.start") as? Double
        if let end, Date(timeIntervalSince1970: end) <= Date() {
            if m == .lid { applySleepDisabled(false) }
            persistClear()
            return
        }
        createAssertions(preventSystemSleep: m == .lid)
        mode = m
        startDate = start.map { Date(timeIntervalSince1970: $0) } ?? Date()
        endDate = end.map { Date(timeIntervalSince1970: $0) }
        if m == .lid { applySleepDisabled(true, revertOnFailure: true) }
    }

    private func persistClear() {
        defaults.removeObject(forKey: "awake.mode")
        defaults.removeObject(forKey: "awake.start")
        defaults.removeObject(forKey: "awake.end")
    }

    // MARK: - Système (pmset / sudoers)

    nonisolated static func runPmset(_ value: Int) -> Bool {
        run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "\(value)"]).status == 0
    }

    nonisolated static func readSleepDisabled() -> Bool {
        let out = run("/usr/bin/pmset", ["-g"]).output
        for line in out.split(separator: "\n") where line.contains("SleepDisabled") {
            return line.trimmingCharacters(in: .whitespaces).hasSuffix("1")
        }
        return false
    }

    nonisolated static func checkHelper() -> Bool {
        run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"]).status == 0
    }

    nonisolated static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Installe une règle sudoers limitée à `pmset -a disablesleep 0|1` (invite de mot de passe macOS, une seule fois).
    func installLidHelper() {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            errorMessage = "Nom d'utilisateur inattendu."
            return
        }
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        let tmp = "/tmp/llm-helper.sudoers"
        let shell = "echo '\(rule)' > \(tmp) && /usr/sbin/visudo -cf \(tmp) && /usr/sbin/chown root:wheel \(tmp) && /bin/chmod 440 \(tmp) && /bin/mv \(tmp) /etc/sudoers.d/llm-helper"
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")
        var err: NSDictionary?
        script?.executeAndReturnError(&err)
        if let err {
            let code = err[NSAppleScript.errorNumber] as? Int
            errorMessage = code == -128 ? nil : "Configuration refusée ou échouée."
        } else {
            errorMessage = nil
        }
        refreshSystemState()
    }
}

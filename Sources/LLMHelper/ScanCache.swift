import Foundation

/// Cache disque léger (chemin → mtime + taille + évènements déjà extraits) pour éviter
/// de re-parser ~1 Go de logs locaux à chaque lancement de l'app (< 0,3 s au lieu de ~8 s).
final class ScanCache: @unchecked Sendable {
    static let shared = ScanCache()

    struct Entry: Codable {
        var mtime: TimeInterval
        var size: Int
        var events: [UsageEvent]
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var dirty = false

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    init() {
        load()
    }

    func lookup(path: String, mtime: Date, size: Int) -> [UsageEvent]? {
        let mt = mtime.timeIntervalSince1970
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[path], abs(e.mtime - mt) < 0.001, e.size == size else { return nil }
        return e.events
    }

    func store(path: String, mtime: Date, size: Int, events: [UsageEvent]) {
        lock.lock()
        entries[path] = Entry(mtime: mtime.timeIntervalSince1970, size: size, events: events)
        dirty = true
        lock.unlock()
    }

    func flushIfNeeded() {
        let snapshot: [String: Entry]? = {
            lock.lock(); defer { lock.unlock() }
            guard dirty else { return nil }
            dirty = false
            // Purge des fichiers qui n'existent plus ou datent de plus de 45 jours
            let cutoff = Date().addingTimeInterval(-45 * 86400).timeIntervalSince1970
            let fm = FileManager.default
            entries = entries.filter { $0.value.mtime >= cutoff && fm.fileExists(atPath: $0.key) }
            return entries
        }()
        guard let snapshot else { return }
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: AppPaths.scanCache, options: .atomic)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: AppPaths.scanCache),
              let map = try? decoder.decode([String: Entry].self, from: data) else { return }
        lock.lock()
        entries = map
        lock.unlock()
    }
}

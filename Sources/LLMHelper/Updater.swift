import AppKit
import Foundation

/// Vérifie les nouvelles versions sur GitHub Releases (SARX613/LLM-Helper) et met à jour l'app en 1 clic.
@MainActor
final class AppUpdater: ObservableObject {
    static let repo = "SARX613/LLM-Helper"

    @Published private(set) var availableVersion: String?
    @Published private(set) var releaseNotes: String?
    @Published private(set) var isChecking = false
    @Published private(set) var isUpdating = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?

    private var downloadURL: URL?

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    func checkForUpdates(silent: Bool = true) {
        guard !isChecking, !isUpdating else { return }
        isChecking = true
        if !silent { errorMessage = nil; statusMessage = nil }

        Task {
            defer { isChecking = false }
            guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else { return }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("LLM-Helper/\(currentVersion)", forHTTPHeaderField: "User-Agent")

            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    if !silent { statusMessage = "Aucune nouvelle version publiée." }
                    return
                }
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String else { return }
                let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                guard Self.isNewer(latest, than: currentVersion) else {
                    availableVersion = nil
                    downloadURL = nil
                    if !silent { statusMessage = "Tu es déjà à jour (v\(currentVersion))." }
                    return
                }
                let assets = (json["assets"] as? [[String: Any]]) ?? []
                let zipAsset = assets.first {
                    (($0["name"] as? String) ?? "").lowercased() == "llm-helper.zip"
                } ?? assets.first {
                    let n = (($0["name"] as? String) ?? "").lowercased()
                    return n.hasSuffix(".zip") && !n.contains("extension") && !n.contains("firefox")
                }
                guard let urlStr = zipAsset?["browser_download_url"] as? String,
                      let assetURL = URL(string: urlStr) else { return }

                availableVersion = latest
                releaseNotes = (json["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                downloadURL = assetURL
                statusMessage = nil
                errorMessage = nil
            } catch {
                if !silent { errorMessage = "Vérification impossible : \(error.localizedDescription)" }
            }
        }
    }

    func installUpdate() {
        guard !isUpdating, let url = downloadURL else { return }
        isUpdating = true
        errorMessage = nil
        statusMessage = "Téléchargement…"

        Task {
            do {
                var req = URLRequest(url: url, timeoutInterval: 120)
                req.setValue("LLM-Helper/\(currentVersion)", forHTTPHeaderField: "User-Agent")
                let (tmpZip, resp) = try await URLSession.shared.download(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw NSError(domain: "AppUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: "Téléchargement échoué."])
                }

                statusMessage = "Extraction…"
                let fm = FileManager.default
                let workDir = fm.temporaryDirectory.appendingPathComponent("llmhelper-update-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

                let extractOK = await Task.detached(priority: .userInitiated) { () -> Bool in
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    p.arguments = ["-xk", tmpZip.path, workDir.path]
                    try? p.run()
                    p.waitUntilExit()
                    return p.terminationStatus == 0
                }.value
                try? fm.removeItem(at: tmpZip)
                guard extractOK else {
                    throw NSError(domain: "AppUpdater", code: 2, userInfo: [NSLocalizedDescriptionKey: "Archive invalide."])
                }

                // Localise "LLM Helper.app" dans l'archive extraite
                let newApp: URL? = {
                    let direct = workDir.appendingPathComponent("LLM Helper.app")
                    if fm.fileExists(atPath: direct.path) { return direct }
                    if let en = fm.enumerator(at: workDir, includingPropertiesForKeys: nil) {
                        for case let u as URL in en where u.lastPathComponent == "LLM Helper.app" { return u }
                    }
                    return nil
                }()
                guard let newApp else {
                    throw NSError(domain: "AppUpdater", code: 3, userInfo: [NSLocalizedDescriptionKey: "LLM Helper.app introuvable dans l'archive."])
                }

                // Met à jour l'extension navigateur avant redémarrage
                let newExt = newApp.appendingPathComponent("Contents/Resources/extension")
                if fm.fileExists(atPath: newExt.path) {
                    try? fm.removeItem(at: AppPaths.extensionDir)
                    try? fm.copyItem(at: newExt, to: AppPaths.extensionDir)
                }

                let target: URL = Bundle.main.bundleURL.pathExtension == "app"
                    ? Bundle.main.bundleURL
                    : URL(fileURLWithPath: "/Applications/LLM Helper.app")

                statusMessage = "Installation et redémarrage…"

                let pid = ProcessInfo.processInfo.processIdentifier
                let script = """
                while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
                rm -rf \(Self.shellQuote(target.path))
                mv \(Self.shellQuote(newApp.path)) \(Self.shellQuote(target.path))
                xattr -dr com.apple.quarantine \(Self.shellQuote(target.path)) 2>/dev/null || true
                rm -rf \(Self.shellQuote(workDir.path))
                open \(Self.shellQuote(target.path))
                """
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", script]
                try p.run()

                NSApp.terminate(nil)
            } catch {
                isUpdating = false
                statusMessage = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}

import Foundation
import Darwin

/// Lit les quotas d'Antigravity via le serveur local du hub (127.0.0.1, HTTPS auto-signé).
/// Le hub publie son port et son jeton dans ~/.gemini/antigravity/daemon/hub_<port>.json ;
/// rien ne sort de la machine.
final class AntigravityReader: NSObject, URLSessionDelegate, @unchecked Sendable {
    private lazy var session: URLSession = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Uniquement la boucle locale.
        if challenge.protectionSpace.host == "127.0.0.1", let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    private struct Hub { let port: Int; let token: String }

    private func hubs() -> [Hub] {
        let dir = ("~/.gemini/antigravity/daemon" as NSString).expandingTildeInPath
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        var out: [(Hub, Date)] = []
        for f in files where f.hasPrefix("hub_") && f.hasSuffix(".json") {
            let path = dir + "/" + f
            guard let data = FileManager.default.contents(atPath: path),
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (o["pid"] as? NSNumber)?.int32Value, kill(pid, 0) == 0,
                  let port = (o["httpsPort"] as? NSNumber)?.intValue, let tok = o["csrfToken"] as? String, !tok.isEmpty else { continue }
            let m = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
            out.append((Hub(port: port, token: tok), m))
        }
        return out.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    private func rpc(_ hub: Hub, _ method: String) async -> Data? {
        guard let url = URL(string: "https://127.0.0.1:\(hub.port)/exa.language_server_pb.LanguageServerService/\(method)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(hub.token, forHTTPHeaderField: "x-codeium-csrf-token")
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    func fetchLimits() async -> ProviderLimits? {
        for hub in hubs() {
            let status = await rpc(hub, "GetUserStatus")
            let plan = status.flatMap { d -> String? in
                let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
                return (((o?["userStatus"] as? [String: Any])?["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any])?["planName"] as? String
            }
            // Source principale : le résumé que l'interface d'Antigravity affiche (semaine + 5 h par groupe).
            if let d = await rpc(hub, "RetrieveUserQuotaSummary"), let l = Self.parseSummary(d, plan: plan) { return l }
            if let d = status, let l = Self.parse(d) { return l }
        }
        return nil
    }

    static func parseSummary(_ data: Data, plan: String?) -> ProviderLimits? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let groups = (root["response"] as? [String: Any])?["groups"] as? [[String: Any]] else { return nil }
        var windows: [LimitWindow] = []
        for g in groups {
            var name = (g["displayName"] as? String) ?? "Modèles"
            name = name.replacingOccurrences(of: " Models", with: "").replacingOccurrences(of: " models", with: "")
                .replacingOccurrences(of: " and ", with: " & ")
            let isGemini = name == "Gemini"
            let rawBuckets = (g["buckets"] as? [[String: Any]]) ?? []
            // Même ordre que Claude : 5 h en premier, semaine ensuite.
            let sortedBuckets = rawBuckets.sorted { a, b in
                let aWeekly = (a["window"] as? String) == "weekly"
                let bWeekly = (b["window"] as? String) == "weekly"
                return !aWeekly && bWeekly
            }
            for b in sortedBuckets {
                if (b["disabled"] as? Bool) == true { continue }   // ex. limite 5 h inactive quand la limite hebdo est atteinte
                guard let rem = (b["remainingFraction"] as? NSNumber)?.doubleValue else { continue }
                let isWeekly = (b["window"] as? String) == "weekly"
                let label: String
                if isGemini {
                    label = isWeekly ? "Semaine" : "Session 5 h"
                } else {
                    label = "\(name) · \(isWeekly ? "semaine" : "5 h")"
                }
                windows.append(LimitWindow(label: label, usedPercent: (1 - rem) * 100,
                                           resetsAt: (b["resetTime"] as? String).flatMap(parseISODate), group: name))
            }
        }
        guard !windows.isEmpty else { return nil }
        return ProviderLimits(windows: windows, plan: plan, updated: Date(), source: "antigravity")
    }

    static func parse(_ data: Data) -> ProviderLimits? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let us = root["userStatus"] as? [String: Any],
              let cfgs = (us["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"] as? [[String: Any]] else { return nil }
        // Les modèles qui partagent le même quota (fraction restante + date de reset) forment un groupe.
        var groups: [String: (labels: [String], remaining: Double, reset: Date?)] = [:]
        for c in cfgs {
            guard let q = c["quotaInfo"] as? [String: Any], let label = c["label"] as? String else { continue }
            let rem = (q["remainingFraction"] as? NSNumber)?.doubleValue ?? 1
            let resetStr = q["resetTime"] as? String
            let key = String(format: "%.3f|", rem) + (resetStr ?? "")
            var g = groups[key] ?? ([], rem, resetStr.flatMap(parseISODate))
            g.labels.append(label)
            groups[key] = g
        }
        guard !groups.isEmpty else { return nil }
        var windows: [LimitWindow] = []
        for (_, g) in groups {
            let firstWords = g.labels.map { $0.split(separator: " ").first.map(String.init) ?? "" }
            let family = Set(firstWords).count == 1 ? firstWords[0] : (firstWords.contains("Gemini") ? "Gemini" : "Modèles")
            windows.append(LimitWindow(label: "\(family) · Antigravity", usedPercent: (1 - g.remaining) * 100, resetsAt: g.reset))
        }
        windows.sort { $0.usedPercent > $1.usedPercent }
        let plan = ((us["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any])?["planName"] as? String
        return ProviderLimits(windows: windows, plan: plan, updated: Date(), source: "antigravity")
    }
}

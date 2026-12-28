import Foundation
import Darwin

/// Lit les quotas d'Antigravity via le serveur local du hub (127.0.0.1).
/// Supporte `httpPort` (Antigravity 2.42+) et `httpsPort` (anciennes versions).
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

    private struct Hub {
        let scheme: String
        let port: Int
        let token: String
    }

    private func hubs() -> [Hub] {
        let dir = ("~/.gemini/antigravity/daemon" as NSString).expandingTildeInPath
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        var out: [(Hub, Date)] = []
        for f in files where f.hasPrefix("hub_") && f.hasSuffix(".json") {
            let path = dir + "/" + f
            guard let data = FileManager.default.contents(atPath: path),
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (o["pid"] as? NSNumber)?.int32Value, kill(pid, 0) == 0,
                  let tok = o["csrfToken"] as? String, !tok.isEmpty else { continue }
            let httpPort = (o["httpPort"] as? NSNumber)?.intValue ?? 0
            let httpsPort = (o["httpsPort"] as? NSNumber)?.intValue ?? 0
            let hub: Hub
            if httpPort > 0 {
                hub = Hub(scheme: "http", port: httpPort, token: tok)
            } else if httpsPort > 0 {
                hub = Hub(scheme: "https", port: httpsPort, token: tok)
            } else {
                continue
            }
            let m = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
            out.append((hub, m))
        }
        return out.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    private func rpc(_ hub: Hub, _ method: String) async -> Data? {
        guard let url = URL(string: "\(hub.scheme)://127.0.0.1:\(hub.port)/exa.language_server_pb.LanguageServerService/\(method)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(hub.token, forHTTPHeaderField: "x-codeium-csrf-token")
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    struct AccountMeta {
        var plan: String?
        var email: String?
        var credits: QuotaCreditInfo?
    }

    private static func extractMeta(from statusData: Data?) -> AccountMeta {
        guard let statusData,
              let o = (try? JSONSerialization.jsonObject(with: statusData)) as? [String: Any],
              let us = o["userStatus"] as? [String: Any] else {
            return AccountMeta()
        }
        let ps = us["planStatus"] as? [String: Any]
        let planInfo = ps?["planInfo"] as? [String: Any]
        let plan = (planInfo?["planName"] as? String) ?? ((us["userTier"] as? [String: Any])?["name"] as? String)
        let email = (us["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var parts: [String] = []
        if let pc = (ps?["availablePromptCredits"] as? NSNumber)?.intValue {
            parts.append("\(pc) prompt")
        }
        if let fc = (ps?["availableFlowCredits"] as? NSNumber)?.intValue {
            parts.append("\(fc) flow")
        }
        let g1Credits = ((us["userTier"] as? [String: Any])?["availableCredits"] as? [[String: Any]]) ?? []
        var hasG1 = false
        for c in g1Credits {
            if let amt = (c["creditAmount"] as? NSNumber)?.intValue, amt > 0 {
                parts.append("\(amt) AI")
                hasG1 = true
            }
        }
        let credits: QuotaCreditInfo? = parts.isEmpty ? nil : QuotaCreditInfo(
            label: hasG1 ? "Crédits AI" : "Crédits legacy Codeium",
            detail: parts.joined(separator: " · "),
            isAvailable: true,
            isLegacyHint: !hasG1
        )
        return AccountMeta(plan: plan, email: (email?.isEmpty == false ? email : nil), credits: credits)
    }

    /// Récupère le compte Antigravity actif (et tout autre hub actif avec un email distinct).
    func fetchAllAccounts() async -> [AccountLimitsSnapshot] {
        var byAccount: [String: AccountLimitsSnapshot] = [:]
        var primary: [AccountLimitsSnapshot] = []
        for hub in hubs() {
            let status = await rpc(hub, "GetUserStatus")
            let meta = Self.extractMeta(from: status)
            let label = meta.email ?? "Antigravity"
            if byAccount[label] != nil { continue }

            let limits: ProviderLimits?
            if let d = await rpc(hub, "RetrieveUserQuotaSummary"), let l = Self.parseSummary(d, meta: meta) {
                limits = l
            } else if let d = status, let l = Self.parse(d, meta: meta) {
                limits = l
            } else {
                limits = nil
            }
            if let limits {
                let snap = AccountLimitsSnapshot(id: "agy:\(label.lowercased())", label: label, limits: limits, isLocalAuto: true)
                byAccount[label] = snap
                primary.append(snap)
            }
        }
        return primary
    }

    func fetchLimits() async -> ProviderLimits? {
        await fetchAllAccounts().first?.limits
    }

    static func parseSummary(_ data: Data, meta: AccountMeta) -> ProviderLimits? {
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
                if (b["disabled"] as? Bool) == true { continue }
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
        return ProviderLimits(
            windows: windows,
            plan: meta.plan,
            updated: Date(),
            source: "antigravity",
            accountLabel: meta.email,
            breakdown: nil,
            credits: meta.credits,
            resetSummary: nil
        )
    }

    static func parse(_ data: Data, meta: AccountMeta? = nil) -> ProviderLimits? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let us = root["userStatus"] as? [String: Any],
              let cfgs = (us["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"] as? [[String: Any]] else { return nil }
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
        let m = meta ?? Self.extractMeta(from: data)
        return ProviderLimits(
            windows: windows,
            plan: m.plan,
            updated: Date(),
            source: "antigravity",
            accountLabel: m.email,
            breakdown: nil,
            credits: m.credits,
            resetSummary: nil
        )
    }
}

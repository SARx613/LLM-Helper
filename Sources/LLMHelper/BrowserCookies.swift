import CommonCrypto
import Foundation
import SQLite3

struct ImportedCookie {
    var provider: Provider
    var browser: String
    var label: String
    var cookieValue: String
}

/// Importation locale (lecture seule, uniquement sur action explicite de l'utilisateur) des cookies
/// `claude.ai` (sessionKey) et `chatgpt.com` (session-token) depuis Firefox, Chrome, Brave, Arc ou Edge.
enum BrowserCookieImporter {
    static func scanAll() -> [ImportedCookie] {
        var found: [ImportedCookie] = []
        found.append(contentsOf: scanFirefox())
        found.append(contentsOf: scanChromium(name: "Chrome", service: "Chrome Safe Storage",
                                              base: "~/Library/Application Support/Google/Chrome"))
        found.append(contentsOf: scanChromium(name: "Brave", service: "Brave Safe Storage",
                                              base: "~/Library/Application Support/BraveSoftware/Brave-Browser"))
        found.append(contentsOf: scanChromium(name: "Arc", service: "Arc Safe Storage",
                                              base: "~/Library/Application Support/Arc/User Data"))
        found.append(contentsOf: scanChromium(name: "Edge", service: "Microsoft Edge Safe Storage",
                                              base: "~/Library/Application Support/Microsoft Edge"))
        // Déduplication par valeur de cookie
        var seen = Set<String>()
        return found.filter { seen.insert("\($0.provider.rawValue)|\($0.cookieValue)").inserted }
    }

    // MARK: - Firefox (SQLite non chiffré)

    private static func scanFirefox() -> [ImportedCookie] {
        let fm = FileManager.default
        let root = ("~/Library/Application Support/Firefox/Profiles" as NSString).expandingTildeInPath
        guard let profiles = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var out: [ImportedCookie] = []
        for prof in profiles {
            let dbPath = "\(root)/\(prof)/cookies.sqlite"
            guard fm.fileExists(atPath: dbPath) else { continue }
            guard let tmp = copyTempDB(dbPath) else { continue }
            defer { try? fm.removeItem(atPath: tmp) }
            out.append(contentsOf: queryFirefox(tmp, profile: prof))
        }
        return out
    }

    private static func queryFirefox(_ path: String, profile: String) -> [ImportedCookie] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return [] }
        defer { sqlite3_close(db) }
        let sql = "SELECT host, name, value FROM moz_cookies WHERE (host LIKE '%claude.ai' AND name = 'sessionKey') OR (host LIKE '%chatgpt.com' AND name LIKE '%session-token%')"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [ImportedCookie] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let hp = sqlite3_column_text(stmt, 0),
                  let np = sqlite3_column_text(stmt, 1),
                  let vp = sqlite3_column_text(stmt, 2) else { continue }
            let host = String(cString: hp), name = String(cString: np), val = String(cString: vp)
            guard !val.isEmpty else { continue }
            let provider: Provider = host.contains("claude.ai") ? .claude : .openai
            out.append(ImportedCookie(provider: provider, browser: "Firefox",
                                      label: "\(provider.shortName) (Firefox)",
                                      cookieValue: "\(name)=\(val)"))
        }
        return out
    }

    // MARK: - Chromium (Chrome, Brave, Arc, Edge — AES-128-CBC via Trousseau macOS)

    private static func scanChromium(name: String, service: String, base: String) -> [ImportedCookie] {
        let fm = FileManager.default
        let root = (base as NSString).expandingTildeInPath
        guard fm.fileExists(atPath: root),
              let entries = try? fm.contentsOfDirectory(atPath: root) else { return [] }

        var cookieDBs: [(profile: String, path: String)] = []
        for e in entries where e == "Default" || e.hasPrefix("Profile ") {
            let p1 = "\(root)/\(e)/Cookies"
            let p2 = "\(root)/\(e)/Network/Cookies"
            if fm.fileExists(atPath: p1) { cookieDBs.append((e, p1)) }
            else if fm.fileExists(atPath: p2) { cookieDBs.append((e, p2)) }
        }
        guard !cookieDBs.isEmpty else { return [] }

        // Ne demande le mot de passe trousseau que si un fichier Cookies contient au moins un cookie cible
        var matches: [(profile: String, host: String, cname: String, enc: Data, plain: String)] = []
        for item in cookieDBs {
            guard let tmp = copyTempDB(item.path) else { continue }
            defer { try? fm.removeItem(atPath: tmp) }
            matches.append(contentsOf: queryChromium(tmp, profile: item.profile))
        }
        guard !matches.isEmpty else { return [] }

        let key = readSafeStoragePassword(service: service).flatMap { deriveKey(password: $0) }
        var out: [ImportedCookie] = []
        for m in matches {
            let val: String
            if !m.plain.isEmpty {
                val = m.plain
            } else if let key, let dec = decryptChromiumCookie(m.enc, key: key) {
                val = dec
            } else {
                continue
            }
            guard !val.isEmpty else { continue }
            let provider: Provider = m.host.contains("claude.ai") ? .claude : .openai
            let suffix = m.profile == "Default" ? name : "\(name) · \(m.profile)"
            out.append(ImportedCookie(provider: provider, browser: name,
                                      label: "\(provider.shortName) (\(suffix))",
                                      cookieValue: "\(m.cname)=\(val)"))
        }
        return out
    }

    private static func queryChromium(_ path: String, profile: String) -> [(String, String, String, Data, String)] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return [] }
        defer { sqlite3_close(db) }
        let sql = "SELECT host_key, name, value, encrypted_value FROM cookies WHERE (host_key LIKE '%claude.ai' AND name = 'sessionKey') OR (host_key LIKE '%chatgpt.com' AND name LIKE '%session-token%')"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, String, Data, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let hp = sqlite3_column_text(stmt, 0),
                  let np = sqlite3_column_text(stmt, 1) else { continue }
            let host = String(cString: hp), cname = String(cString: np)
            let plain = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            var enc = Data()
            if let bp = sqlite3_column_blob(stmt, 3) {
                enc = Data(bytes: bp, count: Int(sqlite3_column_bytes(stmt, 3)))
            }
            out.append((profile, host, cname, enc, plain))
        }
        return out
    }

    private static func copyTempDB(_ path: String) -> String? {
        let fm = FileManager.default
        let dst = fm.temporaryDirectory.appendingPathComponent("llmh-ck-\(UUID().uuidString).sqlite").path
        do {
            try fm.copyItem(atPath: path, toPath: dst)
            return dst
        } catch {
            return nil
        }
    }

    private static func readSafeStoragePassword(service: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static func deriveKey(password: String) -> Data? {
        var key = Data(count: 16)
        let salt = Data("saltysalt".utf8)
        let status = key.withUnsafeMutableBytes { keyBuf in
            salt.withUnsafeBytes { saltBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    password, password.utf8.count,
                    saltBuf.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    1003,
                    keyBuf.baseAddress?.assumingMemoryBound(to: UInt8.self), 16
                )
            }
        }
        return status == kCCSuccess ? key : nil
    }

    private static func decryptChromiumCookie(_ enc: Data, key: Data) -> String? {
        guard enc.count > 3, enc.prefix(3) == Data("v10".utf8) else { return nil }
        let cipher = enc.dropFirst(3)
        let iv = Data(repeating: 0x20, count: 16)
        var out = Data(count: cipher.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            cipher.withUnsafeBytes { cBuf in
                key.withUnsafeBytes { kBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            kBuf.baseAddress, key.count,
                            ivBuf.baseAddress,
                            cBuf.baseAddress, cipher.count,
                            outBuf.baseAddress, outBuf.count,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        let plain = Data(out.prefix(outLen))
        // Chrome 130+ préfixe parfois le cookie déchiffré par 32 octets de hash SHA-256 du host
        if let str = String(data: plain, encoding: .utf8), !str.isEmpty, str.allSatisfy({ $0.isASCII && !$0.isNewline }) {
            return str
        }
        if plain.count > 32, let str = String(data: plain.dropFirst(32), encoding: .utf8), !str.isEmpty {
            return str
        }
        return nil
    }
}

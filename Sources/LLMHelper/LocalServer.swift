import Foundation
import Network

/// Mini serveur HTTP local (127.0.0.1 uniquement) qui reçoit les évènements de l'extension navigateur.
final class LocalServer: @unchecked Sendable {
    static let port: UInt16 = 47821

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "llmhelper.server")
    private let lock = NSLock()
    private var _refreshNonce: Int = 0
    var onMessage: (@Sendable ([String: Any]) -> Void)?
    var statusProvider: (@Sendable () async -> String)?

    func bumpRefreshNonce() {
        lock.lock()
        _refreshNonce += 1
        lock.unlock()
    }

    private var refreshNonce: Int {
        lock.lock(); defer { lock.unlock() }
        return _refreshNonce
    }

    func start() {
        do {
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            l.newConnectionHandler = { [weak self] c in self?.handle(c) }
            l.start(queue: queue)
            listener = l
        } catch {
            NSLog("LLM Helper: serveur local impossible: \(error)")
        }
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        var buffer = Data()

        func receive() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
                guard let self else { c.cancel(); return }
                if let d = data { buffer.append(d) }
                if let req = Self.parse(buffer) {
                    self.respond(c, req)
                } else if isDone || err != nil || buffer.count > 2_000_000 {
                    c.cancel()
                } else {
                    receive()
                }
            }
        }
        receive()
    }

    private struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private static func parse(_ data: Data) -> Request? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<sep.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            if let i = l.firstIndex(of: ":") {
                headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[sep.upperBound...]
        if body.count < len { return nil }
        return Request(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body.prefix(len)))
    }

    private func respond(_ c: NWConnection, _ r: Request) {
        // Seules les extensions navigateur (ou les requêtes sans Origin, ex. curl) sont acceptées.
        if let origin = r.headers["origin"], !origin.hasPrefix("chrome-extension://"),
           !origin.hasPrefix("moz-extension://"), !origin.hasPrefix("safari-web-extension://") {
            send(c, status: "403 Forbidden", body: "{\"error\":\"forbidden\"}")
            return
        }
        if r.method == "OPTIONS" { send(c, status: "204 No Content", body: ""); return }
        if r.method == "POST", r.path.hasPrefix("/event"),
           let obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] {
            onMessage?(obj)
            send(c, status: "200 OK", body: "{\"ok\":true,\"refresh\":\(refreshNonce)}")
            return
        }
        if r.method == "GET", r.path.hasPrefix("/ping") {
            send(c, status: "200 OK", body: "{\"app\":\"llm-helper\",\"refresh\":\(refreshNonce)}")
            return
        }
        if r.method == "GET", r.path.hasPrefix("/status"), let sp = statusProvider {
            Task {
                let body = await sp()
                self.send(c, status: "200 OK", body: body)
            }
            return
        }
        send(c, status: "404 Not Found", body: "{}")
    }

    private func send(_ c: NWConnection, status: String, body: String) {
        let payload = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n" +
            "Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: content-type\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\n" +
            "Connection: close\r\n\r\n\(body)"
        c.send(content: Data(payload.utf8), completion: .contentProcessed { _ in c.cancel() })
    }
}

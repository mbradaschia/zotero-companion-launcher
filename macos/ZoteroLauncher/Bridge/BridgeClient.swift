import Foundation

// One call's outcome, as lib/Client.js classify() has them.
enum BridgeResult {
    case ok([String: Any])
    case noHandshake        // no bridge.json: Zotero isn't running, or the plugin isn't installed
    case zoteroDown         // nothing answers on the port
    case bridgeMissing      // Zotero answers, the bridge's routes don't
    case unauthorized
    case timeout
    case error(String)

    var message: String {
        switch self {
        case .ok: return ""
        case .noHandshake: return "Zotero isn't running, or the Zotero plugin isn't installed"
        case .zoteroDown: return "Zotero isn't running"
        case .bridgeMissing: return "Zotero runs without the Zotero Omarchy Bridge plugin"
        case .unauthorized: return "Zotero refused the token: restart Zotero"
        case .timeout: return "Zotero took too long to answer"
        case .error(let message): return message
        }
    }
}

// JSON POSTs to the Zotero bridge on 127.0.0.1, with the handshake's token. Answers arrive on
// the main queue. An unauthorized answer re-reads the handshake once (Zotero restarted).
//
// The handshake file sits in $TMPDIR, and macOS deletes a file there that nobody has read for three
// days (dirhelper), while Zotero still runs: a bridge before 0.2.8 wrote it only when Zotero started.
// So a missing file doesn't make the client forget the handshake it read, and while Zotero still
// takes that token (an authorized /ping) the file is written back as it was, every ten minutes and
// when the launcher opens: the runner and the iPad companion read the file, not this memory.
final class BridgeClient {
    private(set) var handshake: Handshake?
    private var handshakeData: Data? // the file as it was read: what is written back
    private var restoring = false
    private var keeper: Timer?
    private let session: URLSession
    private let handshakeURL: URL

    init(handshakeURL: URL = Handshake.url(), keepEvery: TimeInterval? = 600) {
        self.handshakeURL = handshakeURL
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:] // localhost only: never through a proxy
        session = URLSession(configuration: config)
        reload(forget: true)
        if let keepEvery {
            keeper = Timer.scheduledTimer(withTimeInterval: keepEvery, repeats: true) { [weak self] _ in self?.keepHandshakeFile() }
        }
    }

    deinit { keeper?.invalidate() }

    func reload() { reload(forget: false) }

    // The file read again. Gone (not unreadable, not bad): the handshake read before stays, and the
    // file is put back if Zotero still takes it. forget: a missing file means no handshake (at start,
    // and when Zotero refused the token).
    func reload(forget: Bool) {
        if let data = try? Data(contentsOf: handshakeURL) {
            handshake = Handshake.parse(data)
            handshakeData = handshake == nil ? nil : data
            return
        }
        guard !forget, handshake != nil, !FileManager.default.fileExists(atPath: handshakeURL.path) else {
            handshake = nil
            handshakeData = nil
            return
        }
        keepHandshakeFile()
    }

    // The file written back when it's gone, only once Zotero answered the token it holds (a bridge
    // that was turned off answers 404, a Zotero that quit doesn't answer, a new token is a 401).
    func keepHandshakeFile(ping: ((@escaping (BridgeResult) -> Void) -> Void)? = nil) {
        guard !restoring, handshake != nil, let data = handshakeData,
              !FileManager.default.fileExists(atPath: handshakeURL.path) else { return }
        restoring = true
        let ping: (@escaping (BridgeResult) -> Void) -> Void = ping ?? { [weak self] done in self?.get("/ping", timeout: 5, completion: done) }
        ping { [weak self] result in
            guard let self else { return }
            self.restoring = false
            guard case .ok = result, self.handshakeData == data,
                  !FileManager.default.fileExists(atPath: self.handshakeURL.path) else { return }
            Self.write(data, to: self.handshakeURL)
        }
    }

    // As the bridge writes it: the folder 0700, the file 0600, put in place by rename.
    @discardableResult
    static func write(_ data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(url.lastPathComponent + ".restore")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            guard rename(temp.path, url.path) == 0 else { try? fm.removeItem(at: temp); return false }
            return true
        } catch {
            try? fm.removeItem(at: temp)
            return false
        }
    }

    func post(_ route: String, _ body: [String: Any], timeout: TimeInterval = 8,
              completion: @escaping (BridgeResult) -> Void) {
        send("POST", route, body, timeout: timeout, retried: false, completion: completion)
    }

    func get(_ route: String, timeout: TimeInterval = 8, completion: @escaping (BridgeResult) -> Void) {
        send("GET", route, nil, timeout: timeout, retried: false, completion: completion)
    }

    private func send(_ method: String, _ route: String, _ body: [String: Any]?, timeout: TimeInterval, retried: Bool,
                      completion: @escaping (BridgeResult) -> Void) {
        if handshake == nil { reload() }
        guard let handshake, let url = URL(string: "http://127.0.0.1:\(handshake.port)/oma-zotero\(route)") else {
            DispatchQueue.main.async { completion(.noHandshake) }
            return
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        for (field, value) in Self.headers(handshake) { request.setValue(value, forHTTPHeaderField: field) }
        if let body { request.httpBody = try? JSONSerialization.data(withJSONObject: body) } // (a GET sends none)
        session.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let result = Self.classify(status: status, data: data, error: error)
            DispatchQueue.main.async {
                if case .unauthorized = result, !retried {
                    self.reload(forget: true)
                    self.send(method, route, body, timeout: timeout, retried: true, completion: completion)
                } else {
                    completion(result)
                }
            }
        }.resume()
    }

    // Zotero drops requests without Zotero-Allowed-Request, and those whose User-Agent starts
    // with "Mozilla/" (lib/Client.js).
    static func headers(_ handshake: Handshake) -> [(String, String)] {
        [("Zotero-Allowed-Request", "1"),
         ("Authorization", "Bearer \(handshake.token)"),
         ("Content-Type", "application/json"),
         ("User-Agent", "ZoteroLauncher-macOS/0.1")]
    }

    static func classify(status: Int, data: Data?, error: Error?) -> BridgeResult {
        if let error = error as? URLError, error.code == .timedOut { return .timeout }
        if status == 0 { return .zoteroDown }
        let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        if status == 200, let object, object["ok"] as? Bool == true { return .ok(object) }
        // Zotero answers unknown routes with a plain-text 404: the bridge isn't installed.
        if status == 404, object?["error"] == nil { return .bridgeMissing }
        if status == 401 { return .unauthorized }
        let detail = object?["error"] as? [String: Any]
        return .error(detail?["message"] as? String ?? "Zotero answered HTTP \(status)")
    }
}
